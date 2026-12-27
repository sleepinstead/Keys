import AppKit
import CryptoKit
import SwiftUI

struct Toast: Identifiable, Equatable {
    var id = UUID()
    var text: String
    var error = false
    var action: String?
    var run: (() -> Void)?
    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}
struct Question { var title: String; var body: String?; var confirm: String; var danger: Bool }

/// Whole-app state: App.tsx, context.tsx, clipboard.ts and updates.tsx.
@MainActor @Observable final class AppModel {
    static let shared = AppModel()

    enum Screen: Equatable { case blank, storage(Int), lock(String), vault(Int), failed(String) }
    private(set) var status: VaultStatus?
    private(set) var error: String?
    /// Bumped on every lock so the vault's state, with everything decrypted, is dropped.
    private(set) var generation = 0
    private(set) var autoFailed = false
    var vault: VaultModel?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var autoStarted = false

    var autoOpening: Bool { generation == 0 && status.map { $0.initialized && !$0.unlocked && $0.autoUnlock } == true && !autoFailed }
    var screen: Screen {
        if let error { return .failed(error) }
        guard let s = status else { return .blank }
        if !s.storage.available { return .storage(generation) }
        if autoOpening { return .blank }
        if !s.unlocked { return .lock("\(generation)-\(s.storage.path)-\(s.initialized)-\(s.credential.type)\(s.credential.length ?? 0)") }
        return .vault(generation)
    }

    func start() {
        observers.append(NotificationCenter.default.addObserver(forName: Core.onLocked, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.locked() } })
        Task { await refresh() }
        updates.start()
    }

    func retry() { error = nil; Task { await refresh() } }

    func refresh() async {
        do {
            let s: VaultStatus = try await Core.get("/status")
            apply(appearance: s.appearance)
            set(s)
        } catch { self.error = error.localizedDescription }
    }

    func set(_ s: VaultStatus) {
        if s.unlocked, vault == nil, let settings = s.settings { vault = VaultModel(self, s, settings); if pairing { pairing = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.pairBrowser() } } }
        if s.unlocked, searching { searching = false; vault?.paletteOpen = true }
        if !s.unlocked { vault?.stop(); vault = nil }
        status = s
        refreshTouch()
        // Automatic unlock applies when opening Keys. After a lock, wait for the user to reopen it.
        if autoOpening, !autoStarted {
            autoStarted = true
            Task {
                do { set(try await Core.send("POST", "/unlock/auto")) } catch { autoFailed = true }
            }
        }
    }

    func updateUnlock(_ s: VaultStatus) {
        guard var now = status else { return }
        // Keys locked while the password or PIN was changing: the lock screen has to ask for the new one.
        if !now.unlocked { if !s.unlocked { status = s }; return }
        (now.credential, now.autoUnlock, now.pin, now.recoveryKit) = (s.credential, s.autoUnlock, s.pin, s.recoveryKit)
        status = now
    }

    /// Every request still in flight comes back "locked" too; only the first one locks the screen.
    func locked(ask: Bool = true) {
        guard status?.unlocked == true else { Task { await refresh() }; return }
        Clipboard.clearNow()
        clearToasts()
        answer(false)
        TipCenter.shared.hide()
        FocusCenter.shared.closeAll()
        vault?.stop()
        vault = nil
        status?.unlocked = false
        status?.settings = nil
        status?.expiresAt = nil
        generation += 1
        if ask { Task { await refresh() } }
    }

    func lock() {
        guard status?.unlocked == true else { return }
        // The status is read only once the core has locked; asked at the same time, it could still say "unlocked".
        locked(ask: false)
        Task { _ = try? await Core.request("POST", "/lock"); await refresh() }
    }

    /// The Mac went to sleep or its screen locked. The core also locks a session only the extension opened.
    func sleep() {
        if vault?.settings.lockOnSleep == true { lock() }
        Task {
            struct Reply: Decodable { var locked: Bool }
            if let r: Reply = try? await Core.send("POST", "/device/sleep"), r.locked { locked() }
        }
    }

    // ---- Touch ID

    /// The open database's identity, and whether this Mac's Touch ID opens it.
    private(set) var touchID: String?
    private(set) var touchOn = false
    private(set) var touchAvailable = false
    func refreshTouch() {
        Task {
            struct Reply: Decodable { var id: String? }
            let r: Reply? = try? await Core.get("/device/id")
            touchID = r?.id
            touchAvailable = touchID != nil && TouchID.available
            touchOn = TouchID.has(touchID) && touchAvailable
        }
    }
    func turnTouchOff() { TouchID.remove(touchID); touchOn = false }
    /// A new password means a new vault key: seal that one, or drop the old record.
    func credentialChanged(to next: String, none: Bool) async {
        let was = TouchID.has(touchID)
        TouchID.remove(touchID)
        if was, !none { try? await TouchID.turnOn(next) }
        refreshTouch()
    }

    /// The menu bar and the shortcut: search now, or right after the next unlock.
    @ObservationIgnored private var searching = false
    func search() { if let vault { vault.paletteOpen = true } else { searching = true } }

    func apply(appearance: String) {
        NSApp.appearance = appearance == "light" ? NSAppearance(named: .aqua) : appearance == "dark" ? NSAppearance(named: .darkAqua) : nil
    }

    /// The extension asked to be connected: open its dialog now, or right after the next unlock.
    @ObservationIgnored private var pairing = false
    func pairBrowser() { if let vault { vault.connectBrowser = true; vault.openSettings("browser") } else { pairing = true } }

    // ---- toasts

    private(set) var toasts: [Toast] = []
    func toast(_ text: String, error: Bool = false, action: String? = nil, run: (() -> Void)? = nil) {
        guard !text.isEmpty else { return }
        let t = Toast(text: text, error: error, action: action, run: run)
        toasts.append(t)
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: (error ? NSAccessibilityPriorityLevel.high : .medium).rawValue])
        toastTime[t.id] = ToastTime(left: action != nil ? 8 : error ? 6 : 3)
        if !toastHold.isEmpty { return }
        runToast(t.id)
    }
    func fail(_ e: Error) { toast((e as? APIError)?.isLocked == true ? "" : e.localizedDescription, error: true) }
    func dismiss(_ t: Toast) { endToast(t.id) }

    /// Messages wait while the pointer or the keyboard is on one, or another app is in front (as in Base UI).
    enum ToastHold { case pointer, keyboard, away }
    private struct ToastTime { var left: TimeInterval; var start: Date? = nil; var timer: Timer? = nil }
    @ObservationIgnored private var toastTime: [Toast.ID: ToastTime] = [:]
    @ObservationIgnored private var toastHold: Set<ToastHold> = []
    func holdToasts(_ why: ToastHold, _ on: Bool) {
        if on, toasts.isEmpty { return }
        let was = toastHold.isEmpty
        if on { toastHold.insert(why) } else { toastHold.remove(why) }
        guard was != toastHold.isEmpty else { return }
        for (id, t) in toastTime {
            if !was { runToast(id); continue }
            t.timer?.invalidate()
            toastTime[id] = ToastTime(left: max(0.001, t.left - Date().timeIntervalSince(t.start ?? Date())))
        }
    }
    private func runToast(_ id: Toast.ID) {
        guard let left = toastTime[id]?.left else { return }
        let timer = Timer(timeInterval: left, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.endToast(id) } }
        RunLoop.main.add(timer, forMode: .common)
        toastTime[id] = ToastTime(left: left, start: Date(), timer: timer)
    }
    private func endToast(_ id: Toast.ID) {
        toastTime.removeValue(forKey: id)?.timer?.invalidate()
        toasts.removeAll { $0.id == id }
        if toasts.isEmpty { toastHold = [] }
    }
    private func clearToasts() {
        for t in toastTime.values { t.timer?.invalidate() }
        (toastTime, toastHold, toasts) = ([:], [], [])
    }

    /// "Undo" for a move to Recently deleted.
    func toastDeleted(_ text: String, _ ids: [String]) {
        toast(text, action: "Undo") { [weak self] in
            Task {
                do { try await Core.request("POST", "/trash/restore", ["ids": ids]); self?.vault?.reloadAll() }
                catch { self?.toast("Couldn’t undo. Restore it from Recently deleted.", error: true) }
            }
        }
    }

    // ---- confirm

    private(set) var question: Question?
    private(set) var asking = false
    @ObservationIgnored private var reply: ((Bool) -> Void)?
    func confirm(_ title: String, _ body: String? = nil, _ label: String, danger: Bool = false) async -> Bool {
        answer(false)
        question = Question(title: title, body: body, confirm: label, danger: danger)
        asking = true
        return await withCheckedContinuation { c in reply = { c.resume(returning: $0) } }
    }
    func answer(_ yes: Bool) { let r = reply; reply = nil; asking = false; r?(yes) }

    // ---- copy

    @discardableResult func copy(_ text: String, _ what: String, secret: Bool = true) async -> Bool {
        let seconds = vault?.settings.clipboardClearSeconds ?? 30
        guard Clipboard.copy(text, clearAfter: secret ? seconds : 0, secret: secret) else { toast("Couldn’t copy. Click inside Keys and try again.", error: true); return false }
        toast(secret && seconds > 0 ? "Copied \(what). Clears in \(Int(seconds))s" : "Copied \(what)")
        return true
    }

    let updates = Updates()
}

/// Clears copied secrets, but never overwrites text that replaced our copy.
@MainActor enum Clipboard {
    #if KEYS_AUDIT
    /// Audit runs leave the user's clipboard alone.
    static let board = Audit.shared == nil ? NSPasteboard.general : NSPasteboard(name: .init("keys.audit.\(ProcessInfo.processInfo.processIdentifier)"))
    #else
    static let board = NSPasteboard.general
    #endif
    private static var timer: DispatchWorkItem?
    private static var pending: SHA256Digest?
    static func copy(_ text: String, clearAfter: Double, secret: Bool) -> Bool {
        timer?.cancel(); timer = nil; pending = nil
        let board = Self.board
        board.clearContents()
        let ok = board.setString(text, forType: .string)
        // Clipboard managers that follow nspasteboard.org leave secrets out of their history.
        if secret { board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
        guard ok, clearAfter > 0 else { return ok }
        pending = SHA256.hash(data: Data(text.utf8))
        let work = DispatchWorkItem { MainActor.assumeIsolated { wipe() } }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter, execute: work)
        return true
    }
    static func wipe() {
        guard let expected = pending else { return }
        pending = nil; timer?.cancel(); timer = nil
        let board = Self.board
        if let now = board.string(forType: .string), SHA256.hash(data: Data(now.utf8)) == expected { board.clearContents() }
    }
    static func clearNow() { wipe() }
}

/// The updater's state, refreshed every minute and after any action.
@MainActor @Observable final class Updates {
    private(set) var status: UpdateStatus?
    var error = ""
    @ObservationIgnored private let started = Date()
    @ObservationIgnored private var timer: Task<Void, Never>?
    func start() { look() }
    #if KEYS_AUDIT
    func pretend(_ state: String) { timer?.cancel(); status = UpdateStatus(state: state, current: "0.0.1", version: "0.0.2") }
    #endif
    private func look() {
        timer?.cancel()
        timer = Task {
            status = (try? await Core.get("/app/update")) ?? status
            let busy = status == nil || status?.state == "downloading" || status?.state == "installing"
            let quick = busy || status?.state == "none" && Date().timeIntervalSince(started) < 60
            try? await Task.sleep(for: .seconds(quick ? 3 : 60))
            if !Task.isCancelled { look() }
        }
    }
    @discardableResult func act(_ action: String) async throws -> UpdateStatus {
        let next: UpdateStatus = try await Core.send("POST", "/app/update/\(action)")
        status = next
        look()
        return next
    }
    func run(_ action: String) {
        error = ""
        Task { do { try await act(action) } catch { self.error = error.localizedDescription } }
    }
}

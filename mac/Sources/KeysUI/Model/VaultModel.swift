import AppKit
import SwiftUI

enum Filter: Hashable { case all, favorites, type(EntryType), category(String) }
enum Page: Hashable { case items(Filter), generator, audit, trash
    var isItems: Bool { if case .items = self { true } else { false } }
    /// The sidebar entry that shows this page.
    var navKey: String {
        guard case .items(let f) = self else { return pane }
        return switch f { case .all: "all"; case .favorites: "favorites"; case .type(let t): "type:\(t)"; case .category(let id): "cat:\(id)" }
    }
    var filter: Filter { if case .items(let f) = self { f } else { .all } }
    /// The pane that shows it: switching lists doesn't fade, switching panes does.
    var pane: String { switch self { case .items: "items"; case .generator: "generator"; case .audit: "audit"; case .trash: "trash" } }
}
enum SortBy { case name, recent }
struct EditorSession: Identifiable { var id: Int; var entry: Entry?; var type: EntryType; var categoryId: String? }

/// Everything about the open vault (VaultShell.tsx). Dropped whole when it locks.
@MainActor @Observable final class VaultModel {
    @ObservationIgnored unowned let app: AppModel
    private(set) var settings: Settings
    private(set) var expiresAt: Double?
    private(set) var entries: [EntrySummary]?
    private(set) var categories: [Category] = []
    var page: Page = .items(.all)
    var selected: String?
    var detailVersion = 0
    var editor: EditorSession?
    var query = ""
    var sort: SortBy = .name
    var navOpen = false
    var paletteOpen = false
    private(set) var auditCount: Int?
    private(set) var trashCount = 0
    private(set) var sync: SyncStatus?
    var settingsOpen = false
    var settingsTarget: String?
    var settingsVisit = 0
    var connectBrowser = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var counter = 0
    @ObservationIgnored var saved: (Entry) -> Void = { _ in }

    init(_ app: AppModel, _ status: VaultStatus, _ settings: Settings) {
        self.app = app
        self.settings = settings
        expiresAt = status.expiresAt
        icons = SiteIcons(self)
        keepSession()
        Task { await loadEntries() }
        Task { await loadCategories() }
        refreshTrash()
        after(1.2) { $0.refreshAudit() }
        timers.append(Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } })
        look()
    }

    func stop() {
        stopped = true
        timers.forEach { $0.invalidate() }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        hiddenTimer?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        icons?.stop()
    }

    private func after(_ s: Double, _ run: @escaping (VaultModel) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in if let self, !self.stopped { run(self) } }
    }

    // ---- session

    @ObservationIgnored private var lastPing = Date()
    @ObservationIgnored private var hiddenTimer: Timer?
    private var hidden: Bool { NSApp.isHidden || FocusCenter.shared.window.map { $0.isMiniaturized || !$0.occlusionState.contains(.visible) } ?? false }

    private func keepSession() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .mouseMoved]) { [weak self] e in
            MainActor.assumeIsolated { self?.active() }
            return e
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
            guard let self, let t = self.expiresAt, nowMs() >= t else { return }
            Task {
                guard let s: VaultStatus = try? await Core.get("/status") else { return }
                if s.unlocked { self.expiresAt = s.expiresAt } else { NotificationCenter.default.post(name: Core.onLocked, object: nil) }
            }
        } })
        let visible: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.visibility() } }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: visible))
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.look() } })
    }
    private func active() {
        guard !stopped, Date().timeIntervalSince(lastPing) >= 20 else { return }
        lastPing = Date()
        struct Ping: Decodable { var expiresAt: Double }
        Task { if let r: Ping = try? await Core.send("POST", "/session/ping") { expiresAt = r.expiresAt } }
    }
    private func visibility() {
        if !hidden { hiddenTimer?.invalidate(); hiddenTimer = nil; look(); return }
        guard settings.lockOnHiddenSeconds > 0, hiddenTimer == nil else { return }
        hiddenTimer = Timer.scheduledTimer(withTimeInterval: settings.lockOnHiddenSeconds, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.app.lock() } }
    }

    // ---- lists

    /// Every load and local change gets a number; an older load that finishes late is dropped.
    @ObservationIgnored private var seq = 0
    func edit(_ change: ([EntrySummary]) -> [EntrySummary]) { seq += 1; entries = change(entries ?? []); index(); icons?.add(entries ?? []) }
    func loadEntries() async {
        seq += 1
        let n = seq
        do {
            let list: [EntrySummary] = try await Core.get("/entries")
            guard n == seq, !stopped else { return }
            if list != entries { entries = list; index() }
            icons?.add(list)
            // The open item was deleted elsewhere: close it.
            if let s = selected, !list.contains(where: { $0.id == s }) { selected = nil }
        } catch { app.fail(error) }
    }
    func loadCategories() async {
        do {
            let list: [Category] = try await Core.get("/categories")
            guard !stopped else { return }
            categories = list
            if case .items(.category(let c)) = page, !list.contains(where: { $0.id == c }) { page = .items(.all) }
        } catch { app.fail(error) }
    }
    func refreshTrash() { Task { if let t: [EntrySummary] = try? await Core.get("/trash"), !stopped { trashCount = t.count } } }
    func reloadAll() {
        Task { await loadEntries() }
        Task { await loadCategories() }
        refreshAudit()
        refreshTrash()
    }

    @ObservationIgnored private var auditTask: Task<Void, Never>?
    @ObservationIgnored private var auditBusy = false
    @ObservationIgnored private var auditAgain = false
    /// Coalesced: a burst of edits asks for one audit, and never two at once.
    func refreshAudit() {
        auditTask?.cancel()
        auditTask = Task { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { await runAudit() } }
    }
    private func runAudit() async {
        if auditBusy { auditAgain = true; return }
        auditBusy = true
        if let r: AuditReport = try? await Core.get("/audit"), !stopped { report(r) }
        auditBusy = false
        if auditAgain { auditAgain = false; await runAudit() }
    }
    func report(_ r: AuditReport) { auditCount = r.items.filter { !$0.issues.isEmpty }.count }

    // The same file on other computers: look every few seconds, and when Keys comes to the front.
    @ObservationIgnored private var looking = false
    @ObservationIgnored private var revision: String?
    @ObservationIgnored private var lastSync = ""
    func look() {
        guard !looking, !stopped, !hidden else { return }
        looking = true
        Task {
            defer { looking = false }
            guard let next: SyncStatus = try? await Core.get("/sync"), !stopped else { return }
            let key = "\(next.revision)|\(next.devices.map { "\($0.name)\(($0.lastSeenAt / 60000).rounded())" })|\(next.conflicts)"
            if key != lastSync { lastSync = key; sync = next }
            // A revision is "file#number": after moving the database it's another file with the same items.
            if let revision, revision != next.revision, file(revision) == file(next.revision) {
                await loadEntries()
                await loadCategories()
                detailVersion += 1
                refreshAudit()
                refreshTrash()
                app.toast("Updated with changes from your other device")
            }
            revision = next.revision
        }
    }
    private func file(_ revision: String) -> Substring { revision[..<(revision.lastIndex(of: "#") ?? revision.endIndex)] }
    func merged() async {
        if let s: SyncStatus = try? await Core.get("/sync") { sync = s; revision = s.revision } // our own change, not another device's
        await loadEntries(); await loadCategories()
        detailVersion += 1
        refreshAudit(); refreshTrash()
    }

    // Searchable text and sort order, built once per list change instead of on every keystroke.
    @ObservationIgnored private var byName: [(e: EntrySummary, hay: String)] = []
    @ObservationIgnored private var cached: (key: String, seq: Int, list: [EntrySummary])?
    @ObservationIgnored private var indexed = 0
    private func index() {
        indexed += 1
        let list = (entries ?? []).map { (e: $0, hay: "\($0.title)\n\($0.username)\n\($0.url)\n\(hostname($0.url))".lowercased()) }
        byName = list.enumerated().sorted { a, b in
            let o = a.element.e.title.compare(b.element.e.title, options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return o == .orderedSame ? a.offset < b.offset : o == .orderedAscending
        }.map(\.element)
    }
    var visible: [EntrySummary] {
        _ = entries
        let filter = page.filter, q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "\(filter)|\(q)|\(sort)"
        if let c = cached, c.key == key, c.seq == indexed { return c.list }
        let words = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var list = byName.filter { r in
            switch filter {
            case .all: break
            case .favorites: if !r.e.favorite { return false }
            case .type(let t): if r.e.type != t { return false }
            case .category(let c): if r.e.categoryId != c { return false }
            }
            return words.allSatisfy { r.hay.contains($0) }
        }.map(\.e)
        if sort == .recent { list.sort { $0.updatedAt > $1.updatedAt } }
        cached = (key, indexed, list)
        return list
    }
    var listTitle: String {
        switch page.filter {
        case .all: "All items"
        case .favorites: "Favorites"
        case .type(let t): t.many
        case .category(let c): categories.first { $0.id == c }?.name ?? "Category"
        }
    }
    var defaultType: EntryType { if case .type(let t) = page.filter { t } else { .login } }

    // ---- settings

    func updateSettings(_ patch: [String: Any]) async throws {
        struct Reply: Decodable { var settings: Settings; var expiresAt: Double }
        let previous = settings.appearance
        if let a = patch["appearance"] as? String { app.apply(appearance: a); settings.appearance = a }
        do {
            let r: Reply = try await Core.send("PUT", "/settings", patch)
            settings = r.settings
            expiresAt = r.expiresAt
            if !settings.categoriesEnabled, case .items(.category) = page { page = .items(.all) }
            icons?.add(entries ?? [])
        } catch {
            if patch["appearance"] != nil { app.apply(appearance: previous); settings.appearance = previous }
            app.fail(error)
            throw error
        }
    }
    func patch(_ p: [String: Any]) { Task { try? await updateSettings(p) } }

    func openSettings(_ target: String? = nil) {
        settingsTarget = target
        settingsVisit += 1
        settingsOpen = true
        navOpen = false
    }
    func closeSettings() { settingsOpen = false; connectBrowser = false }

    // ---- navigation

    func select(_ p: Page) { page = p; navOpen = false; if p.isItems { selected = nil } }
    func openItem(_ id: String) {
        if !page.isItems { page = .items(.all) }
        query = ""
        selected = id
        navOpen = false
    }
    func openEditor(_ entry: Entry?, type: EntryType = .login, category: String? = nil) {
        counter += 1
        var c = category
        if c == nil, settings.categoriesEnabled, case .category(let id) = page.filter { c = id }
        editor = EditorSession(id: counter, entry: entry, type: entry?.type ?? type, categoryId: entry != nil ? entry?.categoryId : c)
        navOpen = false
    }
    func editItem(_ id: String) { Task { do { openEditor(try await Core.get("/entries/\(id)")) } catch { app.fail(error) } } }
    func didSave(_ e: Entry) {
        let new = editor?.entry == nil
        edit { $0.filter { $0.id != e.id } + [e.summary] }
        editor = nil
        if !page.isItems { page = .items(.all) }
        selected = e.id
        detailVersion += 1
        app.toast(new ? "Saved \(e.title)" : "Changes saved")
        refreshAudit()
    }
    func changed(_ e: Entry) {
        edit { $0.map { $0.id == e.id ? e.summary : $0 } }
        if e.id == selected { detailVersion += 1 }
    }
    func deleted(_ id: String) {
        edit { $0.filter { $0.id != id } }
        if selected == id { selected = nil }
        refreshAudit()
        refreshTrash()
    }
    func delete(_ id: String, title: String) async {
        do {
            try await Core.request("DELETE", "/entries/\(id)")
            app.toastDeleted("Moved \(title) to Recently deleted", [id])
            deleted(id)
        } catch { app.fail(error) }
    }
    func toggleFavorite(_ id: String, to on: Bool) async throws -> Entry {
        try await Core.request("POST", "/entries/update", ["ids": [id], "favorite": on])
        return try await Core.get("/entries/\(id)")
    }

    // ---- categories

    func addCategory(_ name: String, _ color: String?) async -> Bool {
        do {
            let c: Category = try await Core.send("POST", "/categories", ["name": name])
            if let color { try await Core.request("PUT", "/categories/\(c.id)", ["color": color]) }
            await loadCategories()
            return true
        } catch { app.fail(error); return false }
    }
    func editCategory(_ id: String, name: String? = nil, color: String?? = nil) async -> Bool {
        do {
            if let name { try await Core.request("PUT", "/categories/\(id)", ["name": name]) }
            if let color { try await Core.request("PUT", "/categories/\(id)", ["color": color ?? NSNull()] as [String: Any]) }
            await loadCategories()
            return true
        } catch { app.fail(error); return false }
    }
    func deleteCategory(_ c: Category) async {
        let n = (entries ?? []).filter { $0.categoryId == c.id }.count
        guard await app.confirm("Delete the \(c.name) category?", n > 0 ? "Its \(n == 1 ? "item is" : "\(n) items are") kept and become uncategorised." : "It’s empty, so nothing else changes.", "Delete category", danger: true) else { return }
        do {
            try await Core.request("DELETE", "/categories/\(c.id)")
            if page == .items(.category(c.id)) { page = .items(.all) }
            await loadCategories()
            await loadEntries()
            app.toast("Deleted \(c.name)")
        } catch { app.fail(error) }
    }

    @ObservationIgnored private(set) var icons: SiteIcons?
}

/// Gives logins their website's icon: each once per unlock, two at a time, results in batches.
@MainActor final class SiteIcons {
    private weak var vault: VaultModel?
    private var tried = Set<String>(), queue: [EntrySummary] = [], done: [Entry] = []
    private var running = 0, stopped = false, flushing = false
    init(_ v: VaultModel) { vault = v }
    func stop() { stopped = true; queue = []; done = [] }
    private var on: Bool { vault.map { !$0.settings.hideIcons.login } ?? false }

    func add(_ list: [EntrySummary]) {
        guard on, !stopped else { return }
        for e in list where e.type == .login && e.icon.isEmpty && !e.url.trimmingCharacters(in: .whitespaces).isEmpty && tried.insert("\(e.id):\(e.url)").inserted { queue.append(e) }
        next()
    }
    private func next() {
        while on, !stopped, running < 2, !queue.isEmpty {
            let e = queue.removeFirst()
            running += 1
            Task {
                do {
                    let icon = try await SiteIcons.load(e.url)
                    if !stopped {
                        if on {
                            done.append(try await Core.send("PUT", "/entries/\(e.id)/icon", ["icon": icon, "onlyIfEmpty": true, "expectedUrl": e.url]))
                            flushSoon()
                        } else { queue.insert(e, at: 0) }
                    }
                } catch { if (error as? APIError)?.isLocked == true { stopped = true } }
                running -= 1
                next()
            }
        }
    }
    private func flushSoon() {
        guard !flushing else { return }
        flushing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.flushing = false
            guard !self.stopped, !self.done.isEmpty, let vault = self.vault else { return }
            let batch = Dictionary(self.done.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            self.done = []
            vault.edit { $0.map { e in
                guard let u = batch[e.id], !u.icon.isEmpty, e.icon.isEmpty, u.url == e.url else { return e }
                var e = e; e.icon = u.icon; return e
            } }
            if let s = vault.selected, batch[s] != nil { vault.detailVersion += 1 }
        }
    }

    static func load(_ url: String) async throws -> String {
        struct Reply: Decodable { var icon: String }
        let r: Reply = try await Core.send("POST", "/tools/site-icon", ["url": url])
        guard let comma = r.icon.firstIndex(of: ","), let data = Data(base64Encoded: String(r.icon[r.icon.index(after: comma)...])) else { throw APIError(message: "That image couldn’t be opened", status: 0) }
        return try IconMaker.normalize(data)
    }
    /// Waits for a qualified host instead of looking up partial input like "git".
    static func origin(_ value: String) -> String {
        guard let u = safeHref(value), let host = u.host else { return "" }
        let h = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard h.contains(".") || h.contains(":") else { return "" }
        return "\(u.scheme!.lowercased())://\(host.lowercased())\(u.port.map { ":\($0)" } ?? "")"
    }
}

/// icon.ts: item icons are stored as small square PNGs so the vault stays light.
enum IconMaker {
    static let side = 128
    private static func canvas(_ draw: (CGContext) -> Void) -> String? {
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        draw(ctx)
        guard let image = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }
    static func normalize(_ data: Data) throws -> String {
        if data.count > 5 * 1024 * 1024 { throw APIError(message: "That image is larger than 5 MB", status: 0) }
        guard let img = NSImage(data: data), img.size.width > 0 else { throw APIError(message: "That image couldn’t be opened", status: 0) }
        let rep = img.representations.max { $0.pixelsWide < $1.pixelsWide }
        let w = CGFloat(rep.map { $0.pixelsWide > 0 ? $0.pixelsWide : Int($0.size.width) } ?? side), h = CGFloat(rep.map { $0.pixelsHigh > 0 ? $0.pixelsHigh : Int($0.size.height) } ?? side)
        let s = CGFloat(side), k = min(s / w, s / h)
        guard let out = canvas({ ctx in
            let g = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = g
            g.imageInterpolation = .high
            img.draw(in: NSRect(x: (s - w * k) / 2, y: (s - h * k) / 2, width: w * k, height: h * k), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }) else { throw APIError(message: "That image couldn’t be opened", status: 0) }
        return out
    }
    /// A line icon in a colour on a light tint of it.
    static func glyph(_ name: String, _ color: RGBA) -> String? {
        canvas { ctx in
            let s = CGFloat(side), g = s * 0.5, k = g / 24
            ctx.setFillColor(color.alpha(0.16).ns.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
            ctx.translateBy(x: (s - g) / 2, y: s - (s - g) / 2)
            ctx.scaleBy(x: k, y: -k)
            ctx.setStrokeColor(color.ns.cgColor)
            ctx.setLineWidth(2); ctx.setLineCap(.round); ctx.setLineJoin(.round)
            for p in Icons.parts(name) { ctx.addPath(p.path.cgPath); ctx.strokePath() }
        }
    }
}

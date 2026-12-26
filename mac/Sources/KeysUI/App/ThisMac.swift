import AppKit
import Carbon.HIToolbox
import ServiceManagement

/// Quick access on this Mac: the menu bar icon, the search shortcut and opening at login. Kept in this
/// Mac's preferences, not in the database.
@MainActor @Observable final class ThisMac: NSObject, NSMenuDelegate {
    static let shared = ThisMac()
    @ObservationIgnored var show: (_ search: Bool) -> Void = { _ in }
    @ObservationIgnored private var item: NSStatusItem?
    @ObservationIgnored private var key: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    private let prefs = UserDefaults.standard

    private(set) var menuBar = UserDefaults.standard.bool(forKey: "menuBarIcon")
    private(set) var shortcut = UserDefaults.standard.string(forKey: "searchShortcut") ?? "off"
    private(set) var atLogin = false
    static let shortcuts: [(value: String, label: String)] = [("off", "Off"), ("ctrl-opt-k", "⌃⌥K"), ("opt-cmd-k", "⌥⌘K"), ("ctrl-opt-space", "⌃⌥Space")]
    private static let combos: [String: (Int, Int)] = ["ctrl-opt-k": (kVK_ANSI_K, controlKey | optionKey), "opt-cmd-k": (kVK_ANSI_K, optionKey | cmdKey), "ctrl-opt-space": (kVK_Space, controlKey | optionKey)]

    func start(show: @escaping (_ search: Bool) -> Void) {
        self.show = show
        setMenuBar(menuBar)
        if !setShortcut(shortcut) { shortcut = "off" }
        refreshLogin()
        // Locking when the Mac sleeps, its screen locks or another user takes over.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { AppModel.shared.sleep() } }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in MainActor.assumeIsolated { AppModel.shared.sleep() } }
    }

    // ---- menu bar

    func setMenuBar(_ on: Bool) {
        menuBar = on
        prefs.set(on, forKey: "menuBarIcon")
        if !on { if let item { NSStatusBar.system.removeStatusItem(item) }; item = nil; return }
        guard item == nil else { return }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let picture = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.translateBy(x: 1.5, y: 1.5); c.scaleBy(x: 15 / 24, y: 15 / 24)
            c.setLineWidth(2.2); c.setLineCap(.round); c.setLineJoin(.round)
            for p in Icons.parts("KeyRound") { c.addPath(p.path.cgPath); if p.filled { c.drawPath(using: .fillStroke) } else { c.strokePath() } }
            return true
        }
        picture.isTemplate = true
        i.button?.image = picture
        i.button?.setAccessibilityLabel("Keys")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        i.menu = menu
        item = i
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let open = AppModel.shared.vault != nil
        func add(_ title: String, _ action: Selector, _ on: Bool = true) { let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self; i.isEnabled = on; menu.addItem(i) }
        add("Open Keys", #selector(openKeys))
        add("Search…", #selector(search))
        add("Copy a new password", #selector(newPassword))
        menu.addItem(.separator())
        add("Lock", #selector(lock), open)
        add("Quit Keys", #selector(quit))
    }
    @objc private func openKeys() { show(false) }
    @objc private func search() { show(true) }
    @objc private func newPassword() {
        let app = AppModel.shared
        guard let p = try? (app.vault?.settings.generator ?? GeneratorOptions()).generate() else { return }
        _ = Clipboard.copy(p, clearAfter: app.vault?.settings.clipboardClearSeconds ?? 30, secret: true)
    }
    @objc private func lock() { AppModel.shared.lock() }
    @objc private func quit() { NSApp.terminate(nil) }

    // ---- shortcut

    /// False when another app already uses that shortcut.
    @discardableResult func setShortcut(_ name: String) -> Bool {
        if let key { UnregisterEventHotKey(key) }
        key = nil
        if let (code, mods) = Self.combos[name] {
            if handler == nil {
                var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { ThisMac.shared.show(true) } }
                    return noErr
                }, 1, &kind, nil, &handler)
            }
            guard RegisterEventHotKey(UInt32(code), UInt32(mods), EventHotKeyID(signature: 0x4B45_5953, id: 1), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &key) == noErr else {
                if name != shortcut { setShortcut(shortcut) }
                return false
            }
        }
        shortcut = name
        prefs.set(name, forKey: "searchShortcut")
        return true
    }

    // ---- open at login

    func refreshLogin() { atLogin = SMAppService.mainApp.status == .enabled }
    func setAtLogin(_ on: Bool) throws {
        defer { refreshLogin() }
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        if on, SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            throw APIError(message: "Allow Keys in System Settings, under Login Items.", status: 0)
        }
    }
    /// macOS started Keys itself at login.
    static var openedAtLogin: Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent, e.eventID == AEEventID(kAEOpenApplication) else { return false }
        return e.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
}

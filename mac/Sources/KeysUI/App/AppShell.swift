import AppKit
import SwiftUI

/// The window, menu bar and lifecycle: one window, closing it quits.
@MainActor public final class AppShell: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private var window: NSWindow!
    private var relaunch = false

    public static func main() {
        // Thin grayscale text, as `-webkit-font-smoothing: antialiased` draws it.
        UserDefaults.standard.setVolatileDomain(["AppleFontSmoothing": 0], forName: UserDefaults.argumentDomain)
        wrapLikeTheWeb()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let shell = AppShell()
        app.delegate = shell
        objc_setAssociatedObject(app, "shell", shell, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }

    /// SwiftUI asks for the standard line-break strategy, which moves a word down rather than leave one
    /// alone on the last line. The original's text fills each line first.
    private static func wrapLikeTheWeb() {
        let set = #selector(setter: NSMutableParagraphStyle.lineBreakStrategy)
        guard let m = class_getInstanceMethod(NSMutableParagraphStyle.self, set) else { return }
        let old = unsafeBitCast(method_getImplementation(m), to: (@convention(c) (AnyObject, Selector, UInt) -> Void).self)
        let new: @convention(block) (AnyObject, UInt) -> Void = { style, _ in old(style, set, 0) }
        method_setImplementation(m, imp_implementationWithBlock(new))
    }

    private func alert(_ message: String) {
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Keys can’t start"
        a.informativeText = message
        a.runModal()
    }

    public func applicationDidFinishLaunching(_ n: Notification) {
        let env = ProcessInfo.processInfo.environment, info = Bundle.main.infoDictionary ?? [:]
        let port = env["KEYS_PORT"].flatMap { UInt16($0) }.flatMap { $0 > 0 ? $0 : nil } ?? 5174
        let version = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        // Only a packaged app updates itself.
        let bundle = Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath : ""
        if let problem = Core.start(port: port, version: version, updateURL: info["KeysUpdateURL"] as? String ?? "", updateKey: info["KeysUpdateKey"] as? String ?? "", bundle: bundle) {
            alert(problem)
            exit(1)
        }
        NSApp.mainMenu = menu()
        window = KeysWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Keys"
        window.contentMinSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.isRestorable = false
        let host = NSHostingView(rootView: RootView())
        host.sizingOptions = []
        window.contentView = host
        Chrome.shared.adopt(window)
        FocusCenter.shared.window = window
        Router.shared.install()
        NotificationCenter.default.addObserver(forName: Core.onEvent, object: nil, queue: .main) { [weak self] n in MainActor.assumeIsolated { self?.event(n.object as? String ?? "") } }
        AppModel.shared.start()
        #if KEYS_AUDIT
        if let audit = Audit.shared { audit.begin(window); return }
        #endif
        window.center()
        ThisMac.shared.start { [weak self] search in self?.show(search: search) }
        // Opened by macOS at login with the icon in the menu bar: wait there.
        if ThisMac.shared.menuBar, ThisMac.openedAtLogin { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// From the menu bar, the shortcut or the Dock. The shortcut again puts Keys away.
    private func show(search: Bool) {
        if search, NSApp.isActive, window.isKeyWindow, AppModel.shared.vault?.paletteOpen == true {
            AppModel.shared.vault?.paletteOpen = false
            NSApp.hide(nil)
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.unhide(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if search { AppModel.shared.search() }
    }
    public func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { if !hasVisibleWindows { show(search: false) }; return true }

    private func event(_ name: String) {
        switch name {
        case "restart": relaunch = true; NSApp.terminate(nil)
        case "open", "open:connect-browser":
            show(search: false)
            if name != "open" { AppModel.shared.pairBrowser() }
        default: break
        }
    }

    public func windowDidResignKey(_ n: Notification) { AppModel.shared.holdToasts(.away, true) }
    public func windowDidBecomeKey(_ n: Notification) { AppModel.shared.holdToasts(.away, false) }

    // Closing the window quits, as a single-window utility should; the key is wiped on exit.
    // With the menu bar icon on, Keys stays there instead.
    public func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { !ThisMac.shared.menuBar }
    public func applicationWillTerminate(_ n: Notification) {
        Clipboard.clearNow()
        Core.stop()
        guard relaunch else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 $0 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$1\"", "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundlePath]
        try? p.run()
    }
    public func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // ---- menu bar: Keys, File, Edit, View, Window, Help

    private func menu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.submenu = m
            bar.addItem(i)
            return m
        }
        func item(_ t: String, _ s: String?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: s.map { NSSelectorFromString($0) }, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        let services = item("Services", nil), servicesMenu = NSMenu()
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        _ = add("Keys", [item("About Keys", "orderFrontStandardAboutPanel:"), .separator(), item("Settings…", "showSettings:", ","), .separator(), services, .separator(), item("Hide Keys", "hide:", "h"), item("Hide Others", "hideOtherApplications:", "h", [.command, .option]),
                         .separator(), item("Quit Keys", "terminate:", "q")])
        _ = add("File", [item("New Item", "newItem:", "n"), .separator(), item("Lock Keys", "lockKeys:", "l", [.command, .shift]), .separator(), item("Close Window", "performClose:", "w")])
        _ = add("Edit", [item("Undo", "undo:", "z"), item("Redo", "redo:", "z", [.command, .shift]), .separator(), item("Cut", "cut:", "x"), item("Copy", "copy:", "c"), item("Paste", "paste:", "v"), item("Select All", "selectAll:", "a")])
        _ = add("View", [item("Enter Full Screen", "toggleFullScreen:", "f", [.command, .control])])
        NSApp.windowsMenu = add("Window", [item("Minimize", "performMiniaturize:", "m"), item("Zoom", "performZoom:"), .separator(), item("Close Window", "performClose:", "w")])
        NSApp.helpMenu = add("Help", [])
        return bar
    }
    /// The vault, when it can take a menu command: unlocked, with no dialog in the way.
    private var free: VaultModel? { FocusCenter.shared.layers.count > 1 ? nil : AppModel.shared.vault }
    public func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(showSettings), #selector(newItem): free != nil
        case #selector(lockKeys): AppModel.shared.vault != nil
        default: true
        }
    }
    @objc private func showSettings(_ s: Any?) { show(search: false); free?.openSettings() }
    @objc private func newItem(_ s: Any?) { show(search: false); free?.openEditor(nil) }
    @objc private func lockKeys(_ s: Any?) { AppModel.shared.lock() }
}

/// Keeps text in our fields editable with one shared editor and no surprises from the system.
final class KeysWindow: NSWindow {
    #if KEYS_AUDIT
    override var isKeyWindow: Bool { Audit.shared != nil || super.isKeyWindow }
    override var isMainWindow: Bool { Audit.shared != nil || super.isMainWindow }
    // Animations pause in a covered window; the audit runs behind the user's windows.
    override var occlusionState: NSWindow.OcclusionState { Audit.shared != nil ? .visible : super.occlusionState }
    #endif
    // Tab belongs to FocusCenter.
    override func selectNextKeyView(_ sender: Any?) {}
    override func selectPreviousKeyView(_ sender: Any?) {}
}

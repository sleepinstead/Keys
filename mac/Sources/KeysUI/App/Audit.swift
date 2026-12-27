#if KEYS_AUDIT
import AppKit
import SwiftUI

/// Runs the same scripts as audit/refshot.swift against this app, for side-by-side screenshots:
///   KEYS_AUDIT_SCRIPT=file KEYS_AUDIT_OUT=dir [KEYS_AUDIT_SIZE=1180x780] [KEYS_AUDIT_THEME=dark]
@MainActor final class Audit {
    static let shared: Audit? = {
        let env = ProcessInfo.processInfo.environment
        guard let s = env["KEYS_AUDIT_SCRIPT"], let out = env["KEYS_AUDIT_OUT"], let text = try? String(contentsOfFile: s, encoding: .utf8) else { return nil }
        return Audit(text.split(separator: "\n").map(String.init), out)
    }()
    private let script: [String], out: String
    private var win: NSWindow!
    private var mouse = CGPoint(x: 1, y: 1)
    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private let create = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"), to: CreateImage.self)
    private init(_ s: [String], _ o: String) { (script, out) = (s, o) }

    func begin(_ w: NSWindow) {
        win = w
        setvbuf(stdout, nil, _IOLBF, 0) // a run that gets stopped still shows what it printed
        let env = ProcessInfo.processInfo.environment
        if env["KEYS_AUDIT_REDUCED"] == "1" { Motion.forceReduced = true }
        let size = (env["KEYS_AUDIT_SIZE"] ?? "1180x780").split(separator: "x").compactMap { Double($0) }
        w.setContentSize(NSSize(width: size[0], height: size[1]))
        // The sensor gives up when its mark is covered by another window: off the screen nothing covers it.
        w.setFrameOrigin(NSPoint(x: env["KEYS_AUDIT_TOUCH"] == nil ? 40 : -4000, y: 40))
        if let t = env["KEYS_AUDIT_THEME"] { theme = NSAppearance(named: t == "dark" ? .darkAqua : .aqua); w.appearance = theme }
        w.orderBack(nil)
        Task { await run(); NSApp.terminate(nil) }
    }
    private var theme: NSAppearance?

    private func sleep(_ ms: Double) async { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }

    private func find(_ label: String) -> FocusAnchor? {
        var name = label, nth = 0
        if let r = label.range(of: "#\\d+$", options: .regularExpression) { nth = Int(label[r].dropFirst())!; name = String(label[..<r.lowerBound]) }
        let all = FocusCenter.shared.all.filter { !$0.visibleRect.isEmpty }.sorted { ($0.scope, $0.rect.minY, $0.rect.minX) < ($1.scope, $1.rect.minY, $1.rect.minX) }
        // The newest layer wins, as `inert` does on the web.
        let top = FocusCenter.shared.layers.last ?? 0
        for pool in [all.filter { $0.scope == top }, all] {
            for match in [{ $0 == name }, { $0.hasPrefix(name) }] as [(String) -> Bool] {
                let hit = pool.filter { match($0.label) }
                if hit.indices.contains(nth) { return hit[nth] }
            }
        }
        return nil
    }

    private func point(_ p: CGPoint) -> NSPoint { NSPoint(x: p.x, y: win.contentView!.bounds.height - p.y) }
    private func send(_ type: NSEvent.EventType, _ p: CGPoint, _ mods: NSEvent.ModifierFlags = [], count: Int = 1) {
        guard let e = NSEvent.mouseEvent(with: type, location: point(p), modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) else { return }
        NSApp.postEvent(e, atStart: false)
    }
    private func move(_ p: CGPoint) async {
        mouse = p
        NotificationCenter.default.post(name: .auditPointer, object: p)
        await sleep(30)
    }
    private func click(_ p: CGPoint, mods: NSEvent.ModifierFlags = [], right: Bool = false, count: Int = 1, hold: Double = 40) async {
        await move(p)
        for i in 1 ... count {
            send(right ? .rightMouseDown : .leftMouseDown, p, mods, count: i)
            await sleep(hold)
            send(right ? .rightMouseUp : .leftMouseUp, p, mods, count: i)
            await sleep(30)
        }
    }
    private func key(_ spec: String) async {
        var parts = spec.split(separator: "+").map(String.init), mods: NSEvent.ModifierFlags = []
        let name = parts.removeLast()
        for p in parts { mods.insert(["cmd": .command, "shift": .shift, "alt": .option, "ctrl": .control][p] ?? []) }
        let codes: [String: (UInt16, String)] = ["enter": (36, "\r"), "tab": (48, "\t"), "esc": (53, "\u{1b}"), "backspace": (51, "\u{7f}"), "space": (49, " "), "up": (126, "\u{F700}"), "down": (125, "\u{F701}"),
                                                 "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "home": (115, "\u{F729}"), "f6": (97, "\u{F709}"), "end": (119, "\u{F72B}")]
        let (code, chars) = codes[name] ?? (name == "," ? 43 : 0, name)
        press(code, chars, mods)
        await sleep(40)
    }
    private func press(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                // Straight to the window: the app queue drops keys while another app is active.
                if t == .keyDown {
                    if Router.shared.key(e) { continue }
                    // Menu commands go to the key window, which a check running in the background doesn't have.
                    if mods == .command, chars == "a", let t = win.firstResponder as? NSTextView { t.selectAll(nil); continue }
                    if mods.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: e) == true { continue }
                }
                win.sendEvent(e)
            }
        }
    }

    private func shot(_ name: String) {
        // Only this window's content, without the title bar.
        guard let image = create(.null, 8, UInt32(win.windowNumber), 1 | 8)?.takeRetainedValue() else { return print("no image") }
        let k = CGFloat(image.width) / win.frame.width, h = win.contentView!.bounds.height
        let crop = image.cropping(to: CGRect(x: 0, y: CGFloat(image.height) - h * k, width: CGFloat(image.width), height: h * k)) ?? image
        try? NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
    }
    /// Where every labelled control is, for comparing with the web side's dump.
    private func dump(_ name: String) {
        let lines = FocusCenter.shared.all.sorted { ($0.scope, $0.rect.minY, $0.rect.minX) < ($1.scope, $1.rect.minY, $1.rect.minX) }.map { a in
            let r = a.rect
            return "\(a.scope) [\([r.minX, r.minY, r.width, r.height].map { String(format: "%g", ($0 * 100).rounded() / 100) }.joined(separator: " "))] {\(a.label)}\(a.state.on ? " focus" : "")\(a.enabled ? "" : " off")"
        }
        try? lines.joined(separator: "\n").write(toFile: "\(out)/\(name).txt", atomically: true, encoding: .utf8)
    }

    private var laps: [Double] = [], lap = Date(), ticker: Timer?
    private func tick() { let now = Date(); laps.append(now.timeIntervalSince(lap)); lap = now }

    /// What the app is showing, as one line for the behaviour checks.
    private func state(_ name: String) {
        let a = AppModel.shared, v = a.vault, c = FocusCenter.shared
        let e = v?.selected.flatMap { id in v?.entries?.first { $0.id == id } }
        print("[\(name)] unlocked=\(v != nil) page=\(v.map { "\($0.page)" } ?? "-") items=\(v?.entries?.count ?? -1) shown=\(v?.visible.count ?? -1) trash=\(v?.trashCount ?? -1) selected=\(e?.title ?? "-") editor=\(v?.editor != nil) settings=\(v?.settingsOpen ?? false) palette=\(v?.paletteOpen ?? false) layers=\(c.layers.count) focus={\(c.current?.label ?? "-")} ring=\(c.current?.state.ring ?? false) query=\(v?.query ?? "") toasts=\(a.toasts.map(\.text)) board=\(Clipboard.board.string(forType: .string) ?? "nil")")
    }

    private func run() async {
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        for line in script where !line.hasPrefix("//") {
            let cut = line.firstIndex(of: " ") ?? line.endIndex
            let cmd = String(line[..<cut]), arg = cut < line.endIndex ? String(line[line.index(after: cut)...]) : ""
            switch cmd {
            case "wait": await sleep(Double(arg) ?? 0)
            case "shot": shot(arg)
            case "dump": dump(arg)
            case "size":
                let p = arg.split(separator: " ").compactMap { Double($0) }
                win.setContentSize(NSSize(width: p[0], height: p[1])); await sleep(300)
            case "clickat":
                let n = arg.split(separator: " ").compactMap { Double($0) }
                await click(CGPoint(x: n[0], y: n[1]))
            case "move":
                let p = arg.split(separator: " ").compactMap { Double($0) }
                await move(CGPoint(x: p[0], y: p[1]))
            case "type": for c in arg { press(0, String(c), c.isUppercase ? .shift : []); await sleep(8) }
            case "typefile": for c in ((try? String(contentsOfFile: arg, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) { press(0, String(c), []); await sleep(8) }
            case "key": await key(arg)
            case "scroll":
                let p = arg.split(separator: " ").compactMap { Double($0) }
                func scroller(_ v: NSView) -> NSScrollView? {
                    guard !v.isHidden, v.convert(v.bounds, to: nil).contains(point(CGPoint(x: p[0], y: p[1]))) || v.subviews.count > 0 else { return nil }
                    for s in v.subviews.reversed() { if let hit = scroller(s) { return hit } }
                    guard let s = v as? NSScrollView, s.convert(s.bounds, to: nil).contains(point(CGPoint(x: p[0], y: p[1]))), (s.documentView?.frame.height ?? 0) > s.bounds.height + 1 else { return nil }
                    return s
                }
                do {
                    // With a count (x y dy - count), that many steps at 60 a second.
                    let n = p.count > 4 ? Int(p[4]) : 1
                    if let s = scroller(win.contentView!) { for _ in 0 ..< n { let end = max(0, (s.documentView?.frame.height ?? 0) - s.contentView.bounds.height); s.contentView.scroll(to: NSPoint(x: 0, y: min(end, max(0, s.contentView.bounds.minY + p[2])))); s.reflectScrolledClipView(s.contentView); if n > 1 { await sleep(16) } } }
                    await sleep(250)
                }
            case "click", "hover", "rclick", "cmdclick", "shiftclick", "dblclick", "press":
                if arg.hasPrefix("css:") { continue }
                var found = find(arg)
                for _ in 0..<60 where found == nil { await sleep(100); found = find(arg) }
                guard let a = found else { print("not found: \(arg)"); continue }
                let p = CGPoint(x: a.rect.midX, y: a.rect.midY)
                switch cmd {
                case "hover": await move(p)
                case "rclick": await click(p, right: true)
                case "cmdclick": await click(p, mods: .command)
                case "shiftclick": await click(p, mods: .shift)
                case "dblclick": await click(p, count: 2)
                case "press": await move(p); send(.leftMouseDown, p); await sleep(120)
                default: await click(p)
                }
            case "release": send(.leftMouseUp, mouse); await sleep(30)
            case "menu":
                // Every menu command with its shortcut, and whether it can be chosen now.
                for m in NSApp.mainMenu!.items.compactMap(\.submenu) {
                    m.update()
                    print("\(m.title): \(m.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { "\($0.title)\($0.isEnabled ? "" : " (off)")" }.joined(separator: ", "))")
                }
            case "drag":
                // x y dx dy, in ten steps
                let n = arg.split(separator: " ").compactMap { Double($0) }
                await move(CGPoint(x: n[0], y: n[1])); send(.leftMouseDown, mouse)
                for i in 1 ... 10 { let p = CGPoint(x: n[0] + n[2] * Double(i) / 10, y: n[1] + n[3] * Double(i) / 10); send(.leftMouseDragged, p); await sleep(16) }
                send(.leftMouseUp, CGPoint(x: n[0] + n[2], y: n[1] + n[3])); await sleep(30)
            case "toast": AppModel.shared.toast(arg, error: arg.hasPrefix("!"), action: arg.hasPrefix("+") ? "Undo" : nil)
            case "hideapp": arg == "on" ? NSApp.hide(nil) : NSApp.unhideWithoutActivation()
            case "away": arg == "on" ? AppModel.shared.holdToasts(.away, true) : AppModel.shared.holdToasts(.away, false)
            case "theme": AppModel.shared.apply(appearance: arg); win.appearance = nil; theme = nil
            case "update": AppModel.shared.updates.pretend(arg)
            case "activate":
                NSApp.activate()
                await sleep(900)
                // Windows of other processes that belong to a Touch ID prompt would show up here.
                let on = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { $0[kCGWindowOwnerName as String] as? String }
                print("active: \(NSApp.isActive), windows of: \(Set(on).sorted())")
            case "sleep": AppModel.shared.sleep()
            case "thismac":
                // Puts every setting back: they live in this Mac's preferences.
                let m = ThisMac.shared, was = (m.menuBar, m.shortcut)
                m.setMenuBar(true)
                print("menu bar: \(m.menuBar), quits on close: \(NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) ?? true), shortcuts: \(ThisMac.shortcuts.map { "\($0.label) \(m.setShortcut($0.value))" })")
                let menu = NSMenu(); m.menuNeedsUpdate(menu); print("menu: \(menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled ? "" : " (off)") })")
                await sleep(600); shot("menubar")
                m.setMenuBar(was.0); m.setShortcut(was.1)
            case "js": continue
            case "state": state(arg)
            case "say": print(arg, FocusCenter.shared.current?.label ?? "-", terminator: " · ")
            case "saveto": Files.saveTo = URL(fileURLWithPath: arg)
            case "openfrom": Files.openFrom = URL(fileURLWithPath: arg)
            case "board": Clipboard.board.clearContents(); Clipboard.board.setString(arg.replacingOccurrences(of: "\\n", with: "\n"), forType: .string)
            case "until":
                // Waits for a control with this label, then says how long it took.
                let t = Date()
                while find(arg) == nil, Date().timeIntervalSince(t) < 15 { await sleep(5) }
                print("until \(arg): \(find(arg) == nil ? "never" : "\(Int(Date().timeIntervalSince(t) * 1000)) ms")")
            case "busy":
                // The longest time the main thread was stuck since the last "busy", other commands included.
                if ticker == nil {
                    ticker = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
                    RunLoop.main.add(ticker!, forMode: .common)
                    laps = []; lap = Date()
                }
                await sleep(Double(arg) ?? 1000)
                print("busy: worst \(Int((laps.max() ?? 0) * 1000)) ms, \(laps.filter { $0 > 0.02 }.count) of \(laps.count) over 20 ms")
                laps = []; lap = Date()
            case "quit": return
            default: print("unknown: \(line)")
            }
        }
    }
}
#endif

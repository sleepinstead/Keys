// The reference side of the audit: shows the original web UI in a WKWebView (what the Tauri app
// uses) and drives it with the same script the native app runs (see README.md).
//   swiftc -O refshot.swift -o refshot && ./refshot URL OUTDIR SCRIPT [width height light|dark]
import AppKit
import WebKit

typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
let createImage = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"), to: CreateImage.self)

final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

final class Web: WKWebView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor final class Runner: NSObject, WKNavigationDelegate {
    let out: String, script: [String], win: KeyWindow, web: Web
    var mouse = NSPoint(x: 1, y: 1)
    init(url: URL, out: String, script: [String], size: NSSize, dark: Bool) {
        self.out = out; self.script = script
        win = KeyWindow(contentRect: NSRect(origin: .init(x: 40, y: 40), size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        web = Web(frame: NSRect(origin: .zero, size: size), configuration: cfg)
        super.init()
        web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = web
        win.acceptsMouseMovedEvents = true
        win.orderBack(nil)
        win.makeFirstResponder(web)
        web.navigationDelegate = self
        web.load(URLRequest(url: url))
    }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { Task { await run(); exit(0) } }
    func js(_ s: String) async -> Any? {
        do { return try await web.callAsyncJavaScript(s, arguments: [:], in: nil, contentWorld: .page) } catch { print("js error", error); return nil }
    }
    func sleep(_ ms: Double) async { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }
    func rect(_ label: String) async -> CGRect? {
        let q = String(data: try! JSONSerialization.data(withJSONObject: [label]), encoding: .utf8)!
        let r = await js("""
        const want = \(q)[0]; let nth = 0, name = want;
        const m = want.match(/^(.*)#(\\d+)$/); if (m) { name = m[1]; nth = +m[2]; }
        const vis = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && getComputedStyle(e).visibility !== 'hidden' && !e.closest('[inert]'); };
        const nameOf = (e) => (e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].innerText) || e.getAttribute('placeholder') || e.innerText || '').trim().replace(/\\s+/g, ' ');
        const sel = 'button,a,input,textarea,[role],label,[tabindex]';
        let all = name.startsWith('css:') ? [...document.querySelectorAll(name.slice(4))].filter(vis) : [...document.querySelectorAll(sel)].filter(vis);
        let hit = name.startsWith('css:') ? all : all.filter((e) => nameOf(e) === name);
        if (!hit.length) hit = all.filter((e) => nameOf(e).startsWith(name));
        if (!hit.length) hit = [...document.querySelectorAll('*')].filter((e) => vis(e) && e.children.length === 0 && e.textContent.trim() === name);
        const e = hit[nth]; if (!e) return null;
        const r = e.getBoundingClientRect(); return [r.x, r.y, r.width, r.height];
        """) as? [Double]
        return r.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
    }
    func send(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        let q = NSPoint(x: p.x, y: web.bounds.height - p.y)
        let e = NSEvent.mouseEvent(with: type, location: q, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0)!
        switch type {
        case .mouseMoved: web.mouseMoved(with: e)
        case .rightMouseDown: web.rightMouseDown(with: e)
        case .rightMouseUp: web.rightMouseUp(with: e)
        case .leftMouseDown: web.mouseDown(with: e)
        case .leftMouseUp: web.mouseUp(with: e)
        case .leftMouseDragged: web.mouseDragged(with: e)
        default: win.sendEvent(e)
        }
    }
    func key(_ combo: String) {
        var flags: NSEvent.ModifierFlags = []
        var parts = combo.split(separator: "+").map(String.init)
        let k = parts.popLast() ?? ""
        for p in parts { switch p { case "cmd": flags.insert(.command); case "shift": flags.insert(.shift); case "alt": flags.insert(.option); case "ctrl": flags.insert(.control); default: break } }
        let named: [String: (UInt16, String)] = ["enter": (36, "\r"), "tab": (48, "\t"), "esc": (53, "\u{1b}"), "backspace": (51, "\u{7f}"), "space": (49, " "),
            "up": (126, "\u{F700}"), "down": (125, "\u{F701}"), "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "home": (115, "\u{F729}"), "end": (119, "\u{F72B}")]
        let (code, chars) = named[k] ?? (keyCode(k), flags.contains(.shift) ? k.uppercased() : k)
        if ["up", "down", "left", "right", "home", "end"].contains(k) { flags.insert(.function); flags.insert(.numericPad) }
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            if t == .keyDown { if flags.contains(.command), web.performKeyEquivalent(with: e) { continue }; web.keyDown(with: e) } else { web.keyUp(with: e) }
        }
    }
    func keyCode(_ s: String) -> UInt16 {
        let map: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49]
        return map[Character(s.lowercased())] ?? 0
    }
    func shot(_ name: String) {
        guard let img = createImage(.null, 8, UInt32(win.windowNumber), 1 | 8)?.takeRetainedValue() else { print("no image"); return }
        let scale = CGFloat(img.width) / win.frame.width
        let h = web.bounds.height * scale
        let crop = img.cropping(to: CGRect(x: 0, y: CGFloat(img.height) - h, width: CGFloat(img.width), height: h))!
        try! NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        print("shot", name, crop.width, crop.height)
    }
    func run() async {
        await sleep(300)
        for raw in script {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "quit" { return }
            if line.isEmpty || line.hasPrefix("#") { continue }
            let cmd = String(line.prefix { $0 != " " })
            let arg = String(line.dropFirst(cmd.count)).trimmingCharacters(in: .whitespaces)
            switch cmd {
            case "wait": await sleep(Double(arg) ?? 0)
            case "size":
                let n = arg.split(separator: " ").compactMap { Double($0) }
                win.setContentSize(NSSize(width: n[0], height: n[1])); await sleep(300)
            case "click", "hover", "rclick", "cmdclick", "shiftclick", "dblclick", "press":
                var found = await rect(arg)
                for _ in 0..<60 where found == nil { await sleep(100); found = await rect(arg) }
                guard let r = found else { print("MISSING", arg); continue }
                let p = NSPoint(x: r.midX, y: r.midY)
                send(.mouseMoved, p); await sleep(30)
                if cmd == "hover" { break }
                if cmd == "press" { send(.leftMouseDown, p); break }
                if cmd == "rclick" { send(.rightMouseDown, p); send(.rightMouseUp, p); break }
                let f: NSEvent.ModifierFlags = cmd == "cmdclick" ? .command : cmd == "shiftclick" ? .shift : []
                send(.leftMouseDown, p, flags: f); send(.leftMouseUp, p, flags: f)
                if cmd == "dblclick" { send(.leftMouseDown, p, clicks: 2); send(.leftMouseUp, p, clicks: 2) }
            case "clickat":
                let n = arg.split(separator: " ").compactMap { Double($0) }, p = NSPoint(x: n[0], y: n[1])
                send(.mouseMoved, p); await sleep(30); send(.leftMouseDown, p); send(.leftMouseUp, p)
            case "move":
                let n = arg.split(separator: " ").compactMap { Double($0) }
                send(.mouseMoved, NSPoint(x: n[0], y: n[1]))
            case "type": for c in arg { key(c.isUppercase ? "shift+\(c)" : String(c)); await sleep(8) }
            case "key": key(arg)
            case "shot": shot(arg)
            case "scroll":
                let n = arg.split(separator: " ").compactMap { Double($0) }
                _ = await js("let e = document.elementFromPoint(\(n[0]), \(n[1])); while (e && !(e.scrollHeight > e.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(e).overflowY))) e = e.parentElement; if (e) e.scrollTop += \(n[2]);")
                await sleep(200)
            case "state":
                let r = await js("""
                const a = document.activeElement, t = (e) => (e?.getAttribute?.('aria-label') || e?.labels?.[0]?.innerText || e?.innerText || e?.placeholder || '').split('\\n')[0];
                return `focus={${!a || a === document.body ? '-' : t(a)}} toasts=${JSON.stringify([...document.querySelectorAll('.toast')].map((e) => e.innerText.split('\\n')[0]))} dialogs=${document.querySelectorAll('[role=dialog],[role=alertdialog]').length}`;
                """)
                print("[\(arg)]", r ?? "nil")
            case "until":
                var hit = await rect(arg)
                for _ in 0..<150 where hit == nil { await sleep(100); hit = await rect(arg) }
            case "js": print(await js(arg) ?? "nil")
            case "dump":
                let s = await js(dumpJS) as? String ?? ""
                try? s.write(toFile: "\(out)/\(arg).txt", atomically: true, encoding: .utf8)
            default: print("unknown", cmd)
            }
            await sleep(20)
        }
    }
}

// One line per visible element: tag.class [x y w h] and the computed styles that differ from the parent's or from none.
let dumpJS = """
const out = []; const px = (v) => Math.round(v * 100) / 100;
const walk = (e, d) => {
  const s = getComputedStyle(e); if (s.display === 'none') return;
  const r = e.getBoundingClientRect(); const p = e.parentElement ? getComputedStyle(e.parentElement) : null;
  const a = [];
  const own = [...e.childNodes].filter((n) => n.nodeType === 3 && n.textContent.trim()).map((n) => n.textContent.trim()).join('|');
  if (own || e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') a.push(`font:${s.fontSize}/${s.lineHeight}/${s.fontWeight}${s.fontFamily.includes('Geist') ? '/mono' : ''}${s.letterSpacing !== 'normal' ? '/ls' + s.letterSpacing : ''}`, `c:${s.color}`);
  if (s.backgroundColor !== 'rgba(0, 0, 0, 0)') a.push('bg:' + s.backgroundColor);
  if (s.backgroundImage !== 'none') a.push('bgi:' + s.backgroundImage.slice(0, 160));
  const b = ['Top', 'Right', 'Bottom', 'Left'].map((k) => s['border' + k + 'Style'] === 'none' ? '0' : s['border' + k + 'Width']);
  if (b.some((x) => x !== '0' && x !== '0px')) a.push('bd:' + (new Set(b).size === 1 ? b[0] : b.join(' ')) + ' ' + s.borderTopColor + (s.borderBottomColor !== s.borderTopColor ? '|' + s.borderBottomColor : ''));
  if (s.borderRadius !== '0px') a.push('r:' + s.borderRadius);
  if (s.boxShadow !== 'none') a.push('sh:' + s.boxShadow);
  if (s.padding !== '0px') a.push('p:' + s.padding);
  if (s.display.includes('flex') || s.display.includes('grid')) a.push(s.display + (s.flexDirection === 'column' ? ':col' : '') + (s.gap !== 'normal' ? ' gap:' + s.gap : '') + ' ai:' + s.alignItems + ' jc:' + s.justifyContent);
  if (s.opacity !== '1') a.push('op:' + s.opacity);
  if (s.transform !== 'none') a.push('tf:' + s.transform);
  if (s.position !== 'static' && s.position !== 'relative') a.push(s.position);
  if (e.tagName === 'svg') a.push('stroke:' + s.stroke + '/' + s.strokeWidth);
  const cls = typeof e.className === 'string' ? e.className : (e.getAttribute('class') || '');
  const lab = e.getAttribute('aria-label') || e.getAttribute('placeholder') || '';
  out.push('  '.repeat(d) + e.tagName.toLowerCase() + (cls ? '.' + cls.replace(/ /g, '.') : '') + ` [${px(r.x)} ${px(r.y)} ${px(r.width)} ${px(r.height)}] ` + a.join(' ; ') + (lab ? ` {${lab}}` : '') + (own ? ` "${own.slice(0, 80)}"` : ''));
  if (e.tagName !== 'svg') for (const c of e.children) walk(c, d + 1);
};
walk(document.body, 0); return out.join('\\n');
"""

let a = CommandLine.arguments
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
try? FileManager.default.createDirectory(atPath: a[2], withIntermediateDirectories: true)
let script = try! String(contentsOfFile: a[3], encoding: .utf8).components(separatedBy: "\n")
let size = NSSize(width: a.count > 5 ? Double(a[4])! : 1180, height: a.count > 5 ? Double(a[5])! : 780)
let runner = MainActor.assumeIsolated { Runner(url: URL(string: a[1])!, out: a[2], script: script, size: size, dark: a.last == "dark") }
app.run()

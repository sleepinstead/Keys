import AppKit
import SwiftUI

/// One key press, named the way the web handlers name keys.
struct KeyEvent {
    var key: String
    var mods: NSEvent.ModifierFlags
    var typing: Bool
    var cmd: Bool { mods.contains(.command) }
    var shift: Bool { mods.contains(.shift) }
    var plain: Bool { mods.intersection([.command, .control, .option]).isEmpty }

    init(_ e: NSEvent, typing: Bool) {
        mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        self.typing = typing
        let special: [UInt16: String] = [36: "Enter", 76: "Enter", 48: "Tab", 53: "Escape", 51: "Backspace", 117: "Delete", 49: " ",
                                         126: "ArrowUp", 125: "ArrowDown", 123: "ArrowLeft", 124: "ArrowRight", 115: "Home", 119: "End", 116: "PageUp", 121: "PageDown", 97: "F6"]
        key = special[e.keyCode] ?? (e.charactersIgnoringModifiers ?? "")
    }
}

/// Keys go to the newest layer first (menu, then dialog, then the page), as focus containment does
/// on the web. Whatever nobody takes reaches the focused text field.
@MainActor final class Router {
    static let shared = Router()
    private var layers: [(id: ObjectIdentifier, handle: (KeyEvent) -> Bool)] = []
    private var presses: [(id: ObjectIdentifier, handle: (NSEvent) -> Void)] = []
    private var installed = false

    func install() {
        guard !installed else { return }
        installed = true
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in MainActor.assumeIsolated { self.key(e) ? nil : e } }
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { e in MainActor.assumeIsolated { self.press(e); return e.window === FocusCenter.shared.window && Chrome.shared.drag(e) ? nil : e } }
    }

    func key(_ e: NSEvent) -> Bool {
        let window = e.window ?? NSApp.mainWindow
        guard window?.attachedSheet == nil, window === FocusCenter.shared.window else { return false }
        let editor = window?.firstResponder as? NSTextView
        if editor?.hasMarkedText() == true { return false }
        let k = KeyEvent(e, typing: editor != nil)
        FocusCenter.shared.keyboard = true
        TipCenter.shared.hide()
        for layer in layers.reversed() where layer.handle(k) { return true }
        return FocusCenter.shared.handle(k)
    }

    func press(_ e: NSEvent) {
        guard e.window === FocusCenter.shared.window else { return }
        FocusCenter.shared.keyboard = false
        TipCenter.shared.hide()
        for p in presses.reversed() { p.handle(e) }
        FocusCenter.shared.pressed(e)
    }

    func add(_ o: AnyObject, _ handle: @escaping (KeyEvent) -> Bool) {
        let id = ObjectIdentifier(o)
        if let i = layers.firstIndex(where: { $0.id == id }) { layers[i].handle = handle } else { layers.append((id, handle)) }
    }
    func addPress(_ o: AnyObject, _ handle: @escaping (NSEvent) -> Void) {
        let id = ObjectIdentifier(o)
        if let i = presses.firstIndex(where: { $0.id == id }) { presses[i].handle = handle } else { presses.append((id, handle)) }
    }
    func remove(_ o: AnyObject) {
        layers.removeAll { $0.id == ObjectIdentifier(o) }
        presses.removeAll { $0.id == ObjectIdentifier(o) }
    }
}

/// A view that takes no clicks; used to know where things are and when they're on screen.
class GhostView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }
    var onWindow: ((Bool) -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onWindow?(window != nil) }
    /// In the window's content, from the top left.
    var rect: CGRect {
        guard let content = window?.contentView else { return .zero }
        let r = convert(bounds, to: content)
        return content.isFlipped ? r : CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
    }
}

private struct KeyLayer: NSViewRepresentable {
    var handle: (KeyEvent) -> Bool
    func makeNSView(context: Context) -> GhostView { GhostView() }
    func updateNSView(_ v: GhostView, context: Context) {
        let handle = handle
        v.onWindow = { [weak v] on in
            guard let v else { return }
            if on { Router.shared.add(v, handle) } else { Router.shared.remove(v) }
        }
        if v.window != nil { Router.shared.add(v, handle) }
    }
    static func dismantleNSView(_ v: GhostView, coordinator: ()) { Router.shared.remove(v) }
}

private struct PressOutside: NSViewRepresentable {
    var except: CGRect?
    var action: () -> Void
    func makeNSView(context: Context) -> GhostView { GhostView() }
    func updateNSView(_ v: GhostView, context: Context) {
        let (except, action) = (except, action)
        let handle: (NSEvent) -> Void = { [weak v] e in
            guard let v, let content = v.window?.contentView else { return }
            let p = CGPoint(x: e.locationInWindow.x, y: content.bounds.height - e.locationInWindow.y)
            if !v.rect.contains(p), except?.contains(p) != true { action() }
        }
        v.onWindow = { [weak v] on in
            guard let v else { return }
            if on { Router.shared.addPress(v, handle) } else { Router.shared.remove(v) }
        }
        if v.window != nil { Router.shared.addPress(v, handle) }
    }
    static func dismantleNSView(_ v: GhostView, coordinator: ()) { Router.shared.remove(v) }
}

/// Right clicks only; everything else goes to what's underneath.
private struct RightClick: NSViewRepresentable {
    var action: (CGPoint) -> Void
    final class Target: GhostView {
        var action: ((CGPoint) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let e = NSApp.currentEvent, e.type == .rightMouseDown || (e.type == .leftMouseDown && e.modifierFlags.contains(.control)) else { return nil }
            return superview.map { bounds.contains(convert(point, from: $0)) } == true ? self : nil
        }
        private func open(_ e: NSEvent) {
            guard let content = window?.contentView else { return }
            action?(CGPoint(x: e.locationInWindow.x, y: content.bounds.height - e.locationInWindow.y))
        }
        override func rightMouseDown(with e: NSEvent) { open(e) }
        override func mouseDown(with e: NSEvent) { open(e) }
    }
    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ v: Target, context: Context) { v.action = action }
}

/// `:hover`. The audit harness can't move the real pointer, so it posts where it would be.
private struct HoverMod: ViewModifier {
    @Binding var on: Bool
    @State private var over = false
    @Environment(\.layerID) private var layer
    @Environment(\.veiled) private var veiled
    /// Nothing behind a dialog or an open menu reacts to the pointer.
    private func settle() {
        let c = FocusCenter.shared
        let now = over && (veiled || c.veils == 0 && (c.layers.last == layer || layer < 0))
        if now != on { on = now }
    }
    #if KEYS_AUDIT
    @State private var box = Box()
    final class Box { weak var view: GhostView? }
    struct Where: NSViewRepresentable {
        var box: Box
        func makeNSView(context: Context) -> GhostView { let v = GhostView(); box.view = v; return v }
        func updateNSView(_ v: GhostView, context: Context) { box.view = v }
    }
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).background(Where(box: box))
            .onReceive(NotificationCenter.default.publisher(for: .auditPointer)) { n in
                guard let p = n.object as? CGPoint, let v = box.view else { return }
                let r = v.visibleRect.isEmpty ? .zero : v.rect
                over = r.contains(p)
                settle()
            }
            .onReceive(NotificationCenter.default.publisher(for: .layersChanged)) { _ in settle() }
    }
    #else
    func body(content: Content) -> some View { content.onHover { over = $0; settle() }.onReceive(NotificationCenter.default.publisher(for: .layersChanged)) { _ in settle() } }
    #endif
}
extension Notification.Name { static let auditPointer = Notification.Name("keys.audit.pointer"), layersChanged = Notification.Name("keys.layers") }

private struct VeiledKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues { var veiled: Bool { get { self[VeiledKey.self] } set { self[VeiledKey.self] = newValue } } }
/// An open menu, list or popover: only its own rows hover.
struct Veil: ViewModifier {
    func body(content: Content) -> some View { content.environment(\.veiled, true).onAppear { FocusCenter.shared.veils += 1 }.onDisappear { FocusCenter.shared.veils -= 1 } }
}

extension View {
    func onKeys(_ handle: @escaping (KeyEvent) -> Bool) -> some View { background(KeyLayer(handle: handle)) }
    func onPressOutside(except: CGRect? = nil, _ action: @escaping () -> Void) -> some View { background(PressOutside(except: except, action: action)) }
    func onRightClick(_ action: @escaping (CGPoint) -> Void) -> some View { overlay(RightClick(action: action)) }
    func hover(_ on: Binding<Bool>) -> some View { modifier(HoverMod(on: on)) }
}

// ------------------------------------------------------------------- focus

/// Whether one control has the focus, and whether to show the ring (`:focus-visible`).
@Observable final class FocusState2 { var on = false; var ring = false }

/// Tab order, focus rings and "give the focus back" for every control, including buttons, which
/// AppKit leaves out unless Full Keyboard Access is on.
@MainActor final class FocusCenter {
    static let shared = FocusCenter()
    weak var window: NSWindow?
    /// Until the first click, focus shows its ring, as `:focus-visible` does for `autoFocus`.
    var keyboard = true
    private var anchors = NSHashTable<FocusAnchor>.weakObjects()
    private(set) weak var current: FocusAnchor?
    /// Open dialogs and popovers, newest last: Tab stays inside the newest.
    private(set) var layers: [Int] = [0] { didSet { changed() } }
    var veils = 0 { didSet { changed() } }
    private func changed() { DispatchQueue.main.async { NotificationCenter.default.post(name: .layersChanged, object: nil) } }
    /// Presses inside these don't take the focus away (the palette keeps its field focused).
    private var nextLayer = 0

    func register(_ a: FocusAnchor) { anchors.add(a) }
    func unregister(_ a: FocusAnchor) { anchors.remove(a); if current === a { a.state.on = false; a.state.ring = false; current = nil } }
    func newLayer() -> Int { nextLayer += 1; return nextLayer }
    func open(_ layer: Int) { if !layers.contains(layer) { layers.append(layer) } }
    /// Locking leaves every dialog behind at once, so the lock screen's field can take the focus while they fade.
    func closeAll() { blur(); layers = [0] }
    func close(_ layer: Int) { layers.removeAll { $0 == layer && $0 != 0 } }

    func ordered(_ layer: Int? = nil) -> [FocusAnchor] {
        let want = layer ?? layers.last ?? 0
        return anchors.allObjects.filter { $0.scope == want && $0.enabled && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 }
            .map { a in (a, a.rect, a.enclosingScrollView, a.enclosingScrollView.map { $0.convert($0.bounds, to: nil) } ?? .zero) }
            .sorted { a, b in
                if a.0.group != b.0.group { return a.0.group < b.0.group }
                // What's scrolled out of sight still comes where its scroll area is, not after the footer below it.
                var (x, y) = (a.1, b.1)
                if a.2 !== b.2 {
                    let h = window?.contentView?.bounds.height ?? 0
                    if a.2 != nil { x = CGRect(x: a.3.minX, y: h - a.3.maxY, width: a.3.width, height: a.3.height) }
                    if b.2 != nil { y = CGRect(x: b.3.minX, y: h - b.3.maxY, width: b.3.width, height: b.3.height) }
                }
                // Same row when they overlap vertically by more than half.
                let overlap = min(x.maxY, y.maxY) - max(x.minY, y.minY)
                if overlap > min(x.height, y.height) / 2 { return x.minX < y.minX }
                return x.minY < y.minY
            }.map(\.0)
    }

    func focus(_ a: FocusAnchor?, visible: Bool? = nil) {
        if current !== a { current?.state.on = false; current?.state.ring = false }
        current = a
        guard let a else { return }
        clicked = nil
        a.state.on = true
        a.state.ring = visible ?? keyboard
        if let field = a.field?() {
            if !(field === window?.firstResponder || (window?.firstResponder as? NSTextView)?.delegate === field) {
                window?.makeFirstResponder(field)
                a.scrollToVisible(a.bounds.insetBy(dx: 0, dy: -8))
                // Tab selects what's there; focus given by the app leaves the caret at the end, as on the web.
                if visible != true, let e = window?.firstResponder as? NSTextView { e.selectedRange = NSRange(location: (e.string as NSString).length, length: 0) }
            }
        } else {
            window?.makeFirstResponder(nil)
            a.scrollToVisible(a.bounds)
        }
    }
    func blur() { focus(nil); window?.makeFirstResponder(nil) }

    /// A text field became first responder by itself (a click).
    func fieldFocused(_ a: FocusAnchor?) { if let a, current !== a { focus(a) } }

    func handle(_ k: KeyEvent) -> Bool {
        if k.key == "Tab", k.plain {
            let all = ordered().filter { $0.tabStop }
            guard !all.isEmpty else { return true }
            // After a click, Tab goes on from what was clicked.
            let i = (current ?? clicked).flatMap { c in all.firstIndex { $0 === c } }
            let next = k.shift ? (i.map { $0 - 1 } ?? all.count - 1) : (i.map { $0 + 1 } ?? 0)
            focus(all[(next + all.count) % all.count], visible: true)
            return true
        }
        // F6 goes to the newest message with a button, wherever the focus is.
        if k.key == "F6", let a = ordered(0).last(where: { $0.key == "toast" }) { focus(a, visible: true); return true }
        guard let a = current, a.field == nil, k.plain else { return false }
        if k.key == "Enter" || k.key == " " { a.state.ring = true; a.activate?(); return true }
        return a.keys?(k) ?? false
    }

    func pressed(_ e: NSEvent) {
        guard e.type == .leftMouseDown, let content = window?.contentView else { return }
        let hit = content.hitTest(content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow)
        var v = hit
        while let x = v { if x is NSTextView || x is NSTextField { return }; v = x.superview }
        if keepFocus { return }
        let p = CGPoint(x: e.locationInWindow.x, y: content.bounds.height - e.locationInWindow.y)
        let under = ordered().filter { $0.rect.contains(p) }.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
        // Fields drawn by the app take the focus as the button goes down, like any field.
        if let under, under.clickable { DispatchQueue.main.async { self.focus(under) }; return }
        // Pressing anything that isn't a field takes the focus off it, as in a browser.
        DispatchQueue.main.async { [weak self, weak was = current] in
            if let self, self.current === was { self.blur(); self.clicked = under }
        }
    }
    var keepFocus = false
    private weak var clicked: FocusAnchor?
    /// Where a menu gives the focus back to: the control under this point.
    func focusUnder(_ p: CGPoint) {
        if let a = ordered().filter({ $0.rect.contains(p) }).min(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) { focus(a) }
    }
    func selectAll() { (window?.firstResponder as? NSTextView)?.selectAll(nil) }

    func find(_ layer: Int, where match: (FocusAnchor) -> Bool) -> FocusAnchor? { ordered(layer).first(where: match) }
    /// Whether a control, enabled or not, is at this point.
    func covers(_ p: CGPoint) -> Bool { anchors.allObjects.contains { $0.window != nil && $0.scope >= 0 && $0.rect.contains(p) } }
    #if KEYS_AUDIT
    var all: [FocusAnchor] { anchors.allObjects.filter { $0.window != nil && $0.bounds.width > 0 } }
    #endif
}

final class FocusAnchor: GhostView {
    var state = FocusState2()
    var scope = 0, group = 0
    var enabled = true, tabStop = true, auto = false, closes = false, clickable = false
    var label = "", key: String?
    var activate: (() -> Void)?
    var keys: ((KeyEvent) -> Bool)?
    /// Shared with the text field inside, which may be made before or after this view.
    var box: AnchorBox?
    var field: (() -> NSView?)? { box?.field }
}

private struct LayerIDKey: EnvironmentKey { static let defaultValue = 0 }
private struct GroupKey: EnvironmentKey { static let defaultValue = 0 }
extension EnvironmentValues {
    var layerID: Int { get { self[LayerIDKey.self] } set { self[LayerIDKey.self] = newValue } }
    /// Tab order of the big areas: sidebar, list, detail.
    var focusGroup: Int { get { self[GroupKey.self] } set { self[GroupKey.self] = newValue } }
}

struct Focusable: NSViewRepresentable {
    var state: FocusState2
    var label = "", key: String?
    var enabled = true, tabStop = true, auto = false, closes = false, clickable = false
    var activate: (() -> Void)?
    var keys: ((KeyEvent) -> Bool)?
    var box: AnchorBox?
    @Environment(\.layerID) private var layer
    @Environment(\.focusGroup) private var group

    func makeNSView(context: Context) -> FocusAnchor {
        let v = FocusAnchor()
        v.onWindow = { [weak v] on in
            guard let v else { return }
            MainActor.assumeIsolated {
                guard on else { return FocusCenter.shared.unregister(v) }
                FocusCenter.shared.register(v)
                // `autoFocus`: a field that appears takes the focus, unless it's behind a dialog.
                DispatchQueue.main.async { [weak v] in
                    let c = FocusCenter.shared
                    if let v, v.auto, v.enabled, v.window != nil, c.layers.last == v.scope, c.current !== v { c.focus(v) }
                }
            }
        }
        return v
    }
    func updateNSView(_ v: FocusAnchor, context: Context) {
        (v.state, v.scope, v.group, v.enabled, v.tabStop, v.auto, v.closes, v.clickable) = (state, layer, group, enabled, tabStop, auto, closes, clickable)
        (v.label, v.key, v.activate, v.keys) = (label, key, activate, keys)
        box?.view = v
        v.box = box
    }
    static func dismantleNSView(_ v: FocusAnchor, coordinator: ()) { MainActor.assumeIsolated { FocusCenter.shared.unregister(v) } }
}
final class AnchorBox { weak var view: FocusAnchor?; var field: (() -> NSView?)? }

@MainActor func focusControl(_ key: String, visible: Bool? = nil) {
    let c = FocusCenter.shared
    func look() -> Bool { guard let a = c.ordered().first(where: { $0.key == key }) else { return false }; c.focus(a, visible: visible); return true }
    DispatchQueue.main.async {
        if look() { return }
        // A control that has just appeared may not be laid out yet: look again for 0.3 s, unless the focus moves.
        weak var was = c.current
        Task { for _ in 0 ..< 6 { try? await Task.sleep(for: .milliseconds(50)); if let now = c.current, now !== was { return }; if look() { return } } }
    }
}

// ---------------------------------------------------------------- menu rows

/// Where a menu's rows are, so the release of the mouse picks one: a plain click, or press the
/// trigger, drag to a row and let go, as in Base UI and in Mac menus.
@MainActor final class RowBox {
    final class Row { weak var view: GhostView?; init(_ v: GhostView) { view = v } }
    fileprivate var rows: [Int: Row] = [:]
    fileprivate func row(_ e: NSEvent) -> Int? {
        guard let content = e.window?.contentView, e.window === FocusCenter.shared.window else { return nil }
        let p = CGPoint(x: e.locationInWindow.x, y: content.bounds.height - e.locationInWindow.y)
        return rows.first { $0.value.view.map { !$0.visibleRect.isEmpty && $0.rect.contains(p) } == true }?.key
    }
}
private struct RowMark: NSViewRepresentable {
    var box: RowBox, index: Int
    func makeNSView(context: Context) -> GhostView { let v = GhostView(); box.rows[index] = .init(v); return v }
    func updateNSView(_ v: GhostView, context: Context) { box.rows[index] = .init(v) }
}
private struct RowPicker: NSViewRepresentable {
    var box: RowBox
    var over: (Int?) -> Void, pick: (Int) -> Void
    final class Target: GhostView {
        var over: ((Int?) -> Void)?, pick: ((Int) -> Void)?
        var monitor: Any?
        /// Set once the pointer reached a row with the button down, or a press began while the menu was open.
        var armed = false
    }
    func makeNSView(context: Context) -> Target {
        let v = Target()
        v.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak v, box] e in
            MainActor.assumeIsolated {
                guard let v, v.window != nil, e.window === v.window else { return }
                let row = box.row(e)
                switch e.type {
                case .leftMouseDown: v.armed = row != nil
                case .leftMouseDragged: if row != nil { v.armed = true }; if v.armed { v.over?(row) }
                default: if v.armed, let row { v.pick?(row) }; v.armed = false
                }
            }
            return e
        }
        return v
    }
    func updateNSView(_ v: Target, context: Context) { (v.over, v.pick) = (over, pick) }
    static func dismantleNSView(_ v: Target, coordinator: ()) { if let m = v.monitor { NSEvent.removeMonitor(m) }; v.monitor = nil }
}
extension View {
    func menuRow(_ box: RowBox, _ i: Int) -> some View { background(RowMark(box: box, index: i)) }
    func picksRows(_ box: RowBox, over: @escaping (Int?) -> Void, _ pick: @escaping (Int) -> Void) -> some View { background(RowPicker(box: box, over: over, pick: pick)) }
}

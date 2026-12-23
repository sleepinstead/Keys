import AppKit
import SwiftUI

/// The window has no title bar: the close, minimise and zoom buttons sit in the sidebar above
/// Search, and the empty parts of the top strip move the window.
@MainActor @Observable final class Chrome {
    static let shared = Chrome()
    /// Room for the buttons. Full screen hides them, so it takes none.
    private(set) var full = false
    @ObservationIgnored private weak var window: NSWindow?
    static let left: CGFloat = 18, centre: CGFloat = 23, strip: CGFloat = 46
    /// Where content beside the buttons may start.
    static let clear: CGFloat = 84

    func adopt(_ w: NSWindow) {
        window = w
        w.styleMask.insert(.fullSizeContentView)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        let n = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didChangeBackingPropertiesNotification] {
            n.addObserver(forName: name, object: w, queue: nil) { _ in MainActor.assumeIsolated { Chrome.shared.place() } }
        }
        n.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: w, queue: nil) { _ in MainActor.assumeIsolated { Chrome.shared.full = true } }
        n.addObserver(forName: NSWindow.willExitFullScreenNotification, object: w, queue: nil) { _ in MainActor.assumeIsolated { Chrome.shared.full = false } }
        n.addObserver(forName: NSWindow.didExitFullScreenNotification, object: w, queue: nil) { _ in MainActor.assumeIsolated { Chrome.shared.place() } }
        // AppKit lays the bar out again when the window first shows, or its appearance changes.
        for v in [w.standardWindowButton(.closeButton), w.standardWindowButton(.closeButton)?.superview?.superview].compactMap({ $0 }) {
            v.postsFrameChangedNotifications = true
            n.addObserver(forName: NSView.frameDidChangeNotification, object: v, queue: nil) { _ in MainActor.assumeIsolated { Chrome.shared.place() } }
        }
        place()
        DispatchQueue.main.async { self.place() }
    }

    @ObservationIgnored private var placing = false
    private func place() {
        guard !full, let w = window, let close = w.standardWindowButton(.closeButton), let bar = close.superview, let box = bar.superview, let frame = box.superview, !placing else { return }
        placing = true
        defer { placing = false }
        let r = NSRect(x: 0, y: frame.bounds.height - Self.strip, width: frame.bounds.width, height: Self.strip)
        if box.frame != r { box.frame = r }
        // The narrow layout's header is 52 high, so they centre on that.
        let centre: CGFloat = frame.bounds.width <= 860 ? 26 : Self.centre
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let b = w.standardWindowButton(kind) else { continue }
            let p = NSPoint(x: Self.left + CGFloat(i) * 20, y: bar.bounds.height - centre - b.frame.height / 2)
            if b.frame.origin != p { b.setFrameOrigin(p) }
        }
    }

    /// Moves or zooms the window when the press lands on nothing in the top strip.
    func drag(_ e: NSEvent) -> Bool {
        guard e.type == .leftMouseDown, let w = window, let content = w.contentView, !full else { return false }
        let p = CGPoint(x: e.locationInWindow.x, y: content.bounds.height - e.locationInWindow.y)
        guard p.y >= 4, p.y < 56, p.x > 4, p.x < content.bounds.width - 4 else { return false }
        if p.y < Self.strip, p.x < Self.clear { return false }
        let c = FocusCenter.shared
        guard c.layers.count == 1, !c.covers(p) else { return false }
        if e.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": w.performMiniaturize(nil)
            case "None": break
            default: w.performZoom(nil)
            }
        } else { w.performDrag(with: e) }
        return true
    }
}

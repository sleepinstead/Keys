import SwiftUI

/// Something shown over the window: a dialog, menu, select list or popover. Views declare theirs
/// with `.layer`, and the nearest `LayerHost` draws them, so a menu inside a dialog lands above it.
struct Layer: Identifiable {
    var id: UUID
    var anchor: Anchor<CGRect>?
    var content: (CGRect) -> AnyView
}
struct LayerKey: PreferenceKey {
    static var defaultValue: [Layer] = []
    static func reduce(value: inout [Layer], nextValue: () -> [Layer]) { value += nextValue() }
}

/// `data-starting-style` / `data-ending-style`: false for one frame on the way in, and on the way out.
private struct ShownKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues { var shown: Bool { get { self[ShownKey.self] } set { self[ShownKey.self] = newValue } } }
private struct ShownMod: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View { content.environment(\.shown, on).allowsHitTesting(on) }
}

struct LayerHost: ViewModifier {
    func body(content: Content) -> some View {
        content.overlayPreferenceValue(LayerKey.self) { layers in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    ForEach(layers) { layer in
                        layer.content(layer.anchor.map { geo[$0] } ?? .zero)
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                            .transition(.modifier(active: ShownMod(on: false), identity: ShownMod(on: true)))
                            .id(layer.id)
                    }
                }
                .animation(Motion.fade(0.22), value: layers.map(\.id))
            }
        }
    }
}

private struct LayerSource<Popup: View>: ViewModifier {
    var shown: Bool
    var popup: (CGRect) -> Popup
    @State private var id = UUID()
    @Environment(\.layerID) private var layer
    @Environment(VaultModel.self) private var vault: VaultModel?
    @Environment(AppModel.self) private var app: AppModel?
    func body(content: Content) -> some View {
        content.background {
            Color.clear.anchorPreference(key: LayerKey.self, value: .bounds) { a in
                shown ? [Layer(id: id, anchor: a) { AnyView(popup($0).environment(\.layerID, layer).environment(vault).environment(app)) }] : []
            }
        }
    }
}

extension View {
    func layerHost() -> some View { modifier(LayerHost()) }
    /// Shows `popup` over the window while `shown`; it gets this view's frame.
    func layer<P: View>(_ shown: Bool, @ViewBuilder popup: @escaping (CGRect) -> P) -> some View { modifier(LayerSource(shown: shown, popup: popup)) }
}

// ---------------------------------------------------------------- placement

enum Side { case top, bottom, right }
enum Align { case start, center, end }

/// Base UI's Positioner: beside the anchor, flipped when there's no room, kept 8 px inside the window.
struct Placement: Layout {
    var anchor: CGRect
    var side: Side = .bottom, align: Align = .start
    var offset: CGFloat = 6, pad: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let below = bounds.height - anchor.maxY - offset - pad, above = anchor.minY - offset - pad
        for v in subviews {
            let ideal = v.sizeThatFits(ProposedViewSize(width: bounds.width - 2 * pad, height: nil))
            var side = side
            if side == .bottom, ideal.height > below, above > below { side = .top }
            if side == .top, ideal.height > above, below > above { side = .bottom }
            if side == .right, anchor.maxX + offset + ideal.width > bounds.width - pad { side = .top }
            let room = side == .right ? bounds.height - 2 * pad : side == .bottom ? below : above
            let size = v.sizeThatFits(ProposedViewSize(width: bounds.width - 2 * pad, height: max(40, room)))
            var x: CGFloat, y: CGFloat
            if side == .right {
                (x, y) = (anchor.maxX + offset, anchor.midY - size.height / 2)
            } else {
                y = side == .bottom ? anchor.maxY + offset : anchor.minY - offset - size.height
                x = switch align { case .start: anchor.minX; case .center: anchor.midX - size.width / 2; case .end: anchor.maxX - size.width }
            }
            x = min(max(x, pad), max(pad, bounds.width - pad - size.width))
            y = min(max(y, pad), max(pad, bounds.height - pad - size.height))
            v.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
        }
    }
}

/// The popup's in and out: 0.15 s of opacity and a 2% scale from the anchor.
struct PopMotion: ViewModifier {
    var anchor: CGRect
    @Environment(\.shown) private var shown
    func body(content: Content) -> some View {
        content
            .visualEffect { [shown, anchor, still = Motion.reduced] view, geo in
                let f = geo.frame(in: .global)
                let x = f.width > 0 ? (anchor.midX - f.minX) / f.width : 0.5
                return view.scaleEffect(shown || still ? 1 : 0.98, anchor: UnitPoint(x: min(1, max(0, x)), y: f.minY >= anchor.midY ? 0 : 1))
            }
            .opacity(shown ? 1 : 0)
            .animation(Motion.fade(0.15), value: shown)
    }
}

/// A scroll view only as tall as its content (`overflow-y: auto` in a flex column).
struct FitScroll<Content: View>: View {
    var max: CGFloat = .infinity
    @ViewBuilder var content: Content
    @State private var height: CGFloat = 0
    var body: some View {
        ScrollView(.vertical) {
            content.fixedSize(horizontal: false, vertical: true).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealHeight: min(height, max), maxHeight: min(height, max))
    }
}

// ----------------------------------------------------------------- tooltip

struct Tip: Equatable { var text: String; var sub: String?; var shortcut: String?; var side: Side = .top }

/// One tooltip at a time: 450 ms after the pointer arrives, at once when another was just showing.
@MainActor @Observable final class TipCenter {
    static let shared = TipCenter()
    private(set) var tip: Tip?
    private(set) var rect = CGRect.zero
    @ObservationIgnored private var owner: ObjectIdentifier?
    @ObservationIgnored private var timer: DispatchWorkItem?
    @ObservationIgnored private var hiddenAt = Date.distantPast

    func enter(_ tip: Tip, _ view: FocusAnchor?) {
        guard let view else { return }
        timer?.cancel()
        owner = ObjectIdentifier(view)
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, view.window != nil else { return }
            self.rect = view.rect
            self.tip = tip
        }
        timer = work
        let warm = self.tip != nil || Date().timeIntervalSince(hiddenAt) < 0.4
        DispatchQueue.main.asyncAfter(deadline: .now() + (warm ? 0 : 0.45), execute: work)
    }
    /// The label changed while showing ("Copy" to "Copied").
    func update(_ tip: Tip, _ view: FocusAnchor?) { if let view, owner == ObjectIdentifier(view), self.tip != nil { self.tip = tip } }
    func leave(_ view: FocusAnchor?) { if let view, owner == ObjectIdentifier(view) { hide() } }
    func hide() {
        timer?.cancel()
        owner = nil
        if tip != nil { tip = nil; hiddenAt = Date() }
    }
}

struct TipLayer: View {
    @Environment(\.pal) private var pal
    var body: some View {
        let center = TipCenter.shared
        ZStack {
            if let tip = center.tip {
                Placement(anchor: center.rect, side: tip.side, align: .center, offset: 8) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Txt(tip.text, 12, 500, pal.tooltipText, lh: 1.35)
                            if let sub = tip.sub { Txt(sub, 11.5, 500, pal.tooltipText.alpha(0.65), lh: 1.35) }
                        }
                        if let s = tip.shortcut { Kbd(s, tooltip: true) }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .frame(maxWidth: 260).fixedSize()
                    .box(pal.tooltipBg, radius: 7, shadow: pal.shadowMD)
                    .modifier(PopMotion(anchor: center.rect))
                }
                .transition(.modifier(active: ShownMod(on: false), identity: ShownMod(on: true)))
                .id(tip.side == .top ? center.rect.origin.x : center.rect.origin.y)
            }
        }
        .animation(Motion.fade(0.15), value: center.tip)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

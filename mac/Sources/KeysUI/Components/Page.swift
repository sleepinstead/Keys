import SwiftUI

/// `clamp(20px, 4vw, 48px)`
func pageGutter(_ window: CGSize) -> CGFloat { min(48, max(20, window.width * 0.04)) }

/// A page's scrolling pane with its title bar fixed on top.
struct PageView<Actions: View, Content: View>: View {
    var title: String
    var lede: String
    @ViewBuilder var actions: Actions
    /// Gets the content's width, for the container queries.
    @ViewBuilder var content: (CGFloat) -> Content
    @Environment(\.pal) private var pal
    @Environment(\.windowSize) private var win
    @Environment(\.narrow) private var narrow
    var body: some View {
        let gutter = pageGutter(win)
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Heading(title, 22, 650, ls: -0.02)
                        Txt(lede, 14, 400, pal.text3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
                .padding(EdgeInsets(top: 32, leading: gutter, bottom: 19, trailing: gutter))
                .lineBelow(pal.border)
                ScrollView(.vertical) {
                    content(max(0, geo.size.width - 2 * gutter))
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(EdgeInsets(top: 24, leading: gutter, bottom: 56, trailing: gutter))
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(narrow ? 0 : 1)
    }
}

struct Card<Content: View>: View {
    var pad = EdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 20)
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    init(pad: CGFloat = 20, @ViewBuilder content: () -> Content) { self.pad = EdgeInsets(top: pad, leading: pad, bottom: pad, trailing: pad); self.content = content() }
    init(pad: EdgeInsets, @ViewBuilder content: () -> Content) { self.pad = pad; self.content = content() }
    var body: some View {
        content.padding(pad).padding(1).frame(maxWidth: .infinity, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .circular))
            .box(pal.bg, border: pal.border, radius: 16)
    }
}

struct SideTitle: View {
    var text: String
    @Environment(\.pal) private var pal
    init(_ t: String) { text = t }
    var body: some View { Txt(text, 12.5, 600, pal.text3, lh: 1.2).accessibilityAddTraits(.isHeader) }
}

/// Definition lists: a term with its explanation below.
struct Guide: View {
    var items: [(String, String)]
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items, id: \.0) { t, d in
                VStack(alignment: .leading, spacing: 2) { Txt(t, 13, 600); Txt(d, 12.5, 400, pal.text3, lh: 1.5) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `grid-template-columns: repeat(auto-fit|auto-fill, minmax(min, 1fr))`, rows as tall as their tallest cell.
struct AutoGrid: Layout {
    var min: CGFloat, gap: CGFloat, fit: Bool, fixed: Int?
    init(min: CGFloat, gap: CGFloat, fit: Bool = true, fixed: Int? = nil) { (self.min, self.gap, self.fit, self.fixed) = (min, gap, fit, fixed) }
    private func columns(_ w: CGFloat, _ n: Int) -> Int {
        if let fixed { return fixed }
        let c = max(1, Int((w + gap) / (min + gap)))
        return fit ? Swift.min(c, max(1, n)) : c
    }
    private func rows(_ w: CGFloat, _ s: Subviews) -> (Int, CGFloat, [CGFloat]) {
        let c = columns(w, s.count), cell = (w - gap * CGFloat(c - 1)) / CGFloat(c)
        let heights = stride(from: 0, to: s.count, by: c).map { i in s[i ..< Swift.min(i + c, s.count)].map { $0.sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }.max() ?? 0 }
        return (c, cell, heights)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 0)).width
        guard w.isFinite, !subviews.isEmpty else { return .zero }
        let (_, _, h) = rows(w, subviews)
        return CGSize(width: w, height: h.reduce(0, +) + gap * CGFloat(h.count - 1))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let (c, cell, heights) = rows(b.width, subviews)
        var y = b.minY
        for (r, h) in heights.enumerated() {
            for i in 0 ..< c where r * c + i < subviews.count {
                subviews[r * c + i].place(at: CGPoint(x: b.minX + CGFloat(i) * (cell + gap), y: y), proposal: ProposedViewSize(width: cell, height: h))
            }
            y += h + gap
        }
    }
}

/// Main column with a side column that stays in view while the main one scrolls (`position: sticky`).
struct MainSide<Main: View, Side: View>: View {
    var side: CGFloat, gap: CGFloat, top: CGFloat = 0
    @ViewBuilder var main: Main
    @ViewBuilder var aside: Side
    @State private var area: CGFloat = 0
    @State private var own: CGFloat = 0
    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            main.frame(maxWidth: .infinity, alignment: .topLeading)
            aside.frame(width: side)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { own = $0 }
                .visualEffect { [area, own, top] v, g in
                    v.offset(y: min(max(0, top - g.frame(in: .scrollView).minY), max(0, area - own)))
                }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { area = $0 }
    }
}

/// Words, badges and code pills flowing like inline text, left or centred.
struct Flow: Layout {
    var line: CGFloat, space: CGFloat, center = false
    /// How much taller the first line is, and how far that moves its text down.
    var first: CGFloat = 0, drop: CGFloat = 0
    private func size(_ v: LayoutSubview) -> CGFloat { v[Exact.self] ?? v.sizeThatFits(.unspecified).width }
    private func rows(_ width: CGFloat, _ views: Subviews) -> [[(i: Int, x: CGFloat, w: CGFloat)]] {
        var out: [[(i: Int, x: CGFloat, w: CGFloat)]] = [[]], x: CGFloat = 0
        for (i, v) in views.enumerated() {
            let w = size(v), gap = out[out.count - 1].isEmpty ? 0 : views[i - 1][After.self] ?? (v[Tight.self] ? 0 : space)
            // A full stop stays with the word before it.
            var tail: CGFloat = 0, j = i + 1
            while j < views.count, views[j][Tight.self] { tail += size(views[j]); j += 1 }
            if x + gap + w + tail > width + 1, !out[out.count - 1].isEmpty { out.append([(i, 0, w)]); x = w } else { out[out.count - 1].append((i, x + gap, w)); x += gap + w }
        }
        return out
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 10_000, r = rows(w, subviews)
        return CGSize(width: proposal.width ?? (r.first?.last.map { $0.x + $0.w } ?? 0), height: (CGFloat(r.count) * line + first).rounded(.down))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (n, row) in rows(b.width, subviews).enumerated() {
            let inset = center ? (b.width - (row.last.map { $0.x + $0.w } ?? 0)) / 2 : 0
            for p in row { subviews[p.i].place(at: CGPoint(x: b.minX + inset + p.x, y: b.minY + line * (CGFloat(n) + 0.5) + (n == 0 ? drop : first)), anchor: .leading, proposal: .unspecified) }
        }
    }
    /// No space before this piece (a full stop after a code pill).
    struct Tight: LayoutValueKey { static let defaultValue = false }
    struct After: LayoutValueKey { static let defaultValue: CGFloat? = nil }
    /// The text's own width; a laid-out view's is rounded up to half a point.
    struct Exact: LayoutValueKey { static let defaultValue: CGFloat? = nil }
}
struct FlowText: View {
    enum Piece { case text(String), strong(String), code(String), view(AnyView, CGFloat) }
    var pieces: [Piece], size: CGFloat, color: RGBA, lh: CGFloat = 1.5, center = false
    /// The badge at the start makes the first line taller.
    var badge = false
    @Environment(\.pal) private var pal
    private enum Bit { case word(String, CGFloat, Bool), code(String), view(AnyView, CGFloat) }
    private var bits: [Bit] {
        pieces.flatMap { p -> [Bit] in
            switch p {
            case .text(let s): s.split(separator: " ").enumerated().map { .word(String($1), 400, $0 == 0 && !s.hasPrefix(" ")) }
            case .strong(let s): s.split(separator: " ").map { .word(String($0), 700, false) }
            case .code(let s): [.code(s)]
            case .view(let v, let after): [.view(v, after)]
            }
        }
    }
    var body: some View {
        Flow(line: size * lh, space: (" " as NSString).size(withAttributes: [.font: Type.ns(size)]).width, center: center, first: badge ? 1.25 : 0, drop: badge ? 1.5 : 0) {
            ForEach(Array(bits.enumerated()), id: \.offset) { i, b in
                switch b {
                case .word(let s, let w, let tight): Txt(s, size, w, color, lines: 1).fixedSize().layoutValue(key: Flow.Tight.self, value: tight && i > 0)
                    .layoutValue(key: Flow.Exact.self, value: (s as NSString).size(withAttributes: [.font: Type.ns(size, w)]).width)
                case .code(let s): Txt(s, 12.5, 400, color, lines: 1).fixedSize().modifier(CodePill(text: s, color: color))
                case .view(let v, let after): v.layoutValue(key: Flow.After.self, value: after)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
private struct CodePill: ViewModifier {
    var text: String, color: RGBA
    @Environment(\.pal) private var pal
    func body(content: Content) -> some View { Txt(text, 12.5, 400, color, mono: true, lines: 1).fixedSize().padding(.horizontal, 5).padding(.vertical, 1).box(pal.muted, radius: 6) }
}

import SwiftUI

struct PressState {
    var hover = false, down = false, focus = false
    /// Rows, tabs, chips and links don't dip: they darken at the first touch.
    func fill(_ p: Palette, _ over: RGBA, _ rest: RGBA = .clear) -> RGBA { down ? p.active : hover ? over : rest }
}

/// `:focus-within` for rows that show their buttons while one has the focus.
@Observable final class FocusWithin { var count = 0 }
private struct FocusWithinKey: EnvironmentKey { static let defaultValue: FocusWithin? = nil }
extension EnvironmentValues { var focusWithin: FocusWithin? { get { self[FocusWithinKey.self] } set { self[FocusWithinKey.self] = newValue } } }

/// Every clickable thing: hover, press, keyboard focus, tooltip and accessibility in one place.
struct Press<Content: View>: View {
    var label: String
    var key: String?
    var disabled = false
    var tip: Tip?
    var scale: CGFloat = 1
    var radius: CGFloat = 8
    var ring = true
    var tabStop = true, auto = false, closes = false
    var expanded: Bool?
    var selected: Bool?
    /// Menus and selects open as the button goes down.
    var onDown = false
    var keys: ((KeyEvent) -> Bool)?
    var action: () -> Void
    @ViewBuilder var content: (PressState) -> Content

    @State private var hover = false
    @State private var focus = FocusState2()
    @State private var box = AnchorBox()
    @Environment(\.focusWithin) private var within

    private struct Style: ButtonStyle {
        var make: (Bool) -> AnyView
        func makeBody(configuration: Configuration) -> some View { make(configuration.isPressed) }
    }

    var body: some View {
        Button { if !onDown { action() } } label: { EmptyView() }
            .buttonStyle(Style { down in
                AnyView(
                    content(PressState(hover: hover && !disabled, down: down && !disabled, focus: focus.ring))
                        // SwiftUI fades what a switched-off button shows; the original only does where its styles say so.
                        .environment(\.isEnabled, true)
                        .modifier(RingMod(on: ring && focus.ring, radius: radius))
                        .contentShape(RoundedRectangle(cornerRadius: radius))
                        .scaleEffect(down && !disabled && !Motion.reduced ? scale : 1)
                        .animation(Motion.reduced ? nil : down ? .easeOut(duration: 0.08) : Motion.smooth, value: down)
                        .onChange(of: down) { _, now in if now, onDown { action() } }
                )
            })
            .disabled(disabled)
            .hover($hover)
            .background(Focusable(state: focus, label: label, key: key, enabled: !disabled, tabStop: tabStop, auto: auto, closes: closes, activate: action, keys: keys, box: box))
            .onChange(of: hover) { _, now in
                guard let tip else { return }
                if now { TipCenter.shared.enter(tip, box.view) } else { TipCenter.shared.leave(box.view) }
            }
            .onChange(of: focus.ring) { _, now in
                guard let tip else { return }
                if now { TipCenter.shared.enter(tip, box.view) } else { TipCenter.shared.leave(box.view) }
            }
            .onChange(of: focus.on) { _, now in within?.count += now ? 1 : -1 }
            .onChange(of: tip) { _, now in if let now { TipCenter.shared.update(now, box.view) } }
            .onDisappear { TipCenter.shared.leave(box.view) }
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected == true ? .isSelected : [])
            .accessibilityValue(expanded.map { $0 ? "expanded" : "collapsed" } ?? "")
            .accessibilityAction { if !disabled { action() } }
    }
}
private struct RingMod: ViewModifier {
    var on: Bool, radius: CGFloat
    @Environment(\.pal) private var pal
    func body(content: Content) -> some View { content.ring(on, radius: radius, pal) }
}

// ----------------------------------------------------------------- buttons

struct Glyph { var name: String; var size: CGFloat = 16; var stroke: CGFloat = 2
    init(_ n: String, _ s: CGFloat = 16, _ w: CGFloat = 2) { (name, size, stroke) = (n, s, w) } }

struct Btn: View {
    enum Variant { case primary, secondary, outline, ghost, danger }
    enum Size { case sm, md, lg }
    var title: String
    var variant: Variant = .outline
    var size: Size = .md
    var icon: Glyph?
    var iconRight: Glyph?
    var loading = false, disabled = false, block = false, auto = false
    var leading = false
    var key: String?, label: String?, tip: Tip?
    var radius: CGFloat?, height: CGFloat?, padding: CGFloat?, font: CGFloat?, weight: CGFloat = 550
    var expanded: Bool?
    var onDown = false
    var kbd: String?
    var action: () -> Void
    @Environment(\.pal) private var pal

    init(_ title: String, _ variant: Variant = .outline, _ size: Size = .md, icon: Glyph? = nil, iconRight: Glyph? = nil, loading: Bool = false,
         disabled: Bool = false, block: Bool = false, auto: Bool = false, leading: Bool = false, key: String? = nil, label: String? = nil, tip: Tip? = nil,
         radius: CGFloat? = nil, height: CGFloat? = nil, padding: CGFloat? = nil, font: CGFloat? = nil, weight: CGFloat = 550, expanded: Bool? = nil,
         onDown: Bool = false, kbd: String? = nil, action: @escaping () -> Void) {
        (self.title, self.variant, self.size, self.icon, self.iconRight, self.loading) = (title, variant, size, icon, iconRight, loading)
        (self.disabled, self.block, self.auto, self.leading, self.key, self.label, self.tip) = (disabled, block, auto, leading, key, label, tip)
        (self.radius, self.height, self.padding, self.font, self.weight, self.expanded, self.onDown, self.kbd, self.action) = (radius, height, padding, font, weight, expanded, onDown, kbd, action)
    }

    var body: some View {
        let h = height ?? (size == .sm ? 32 : size == .lg ? 44 : 36)
        let r = radius ?? (size == .sm ? 8 : size == .lg ? 12 : 10)
        let off = disabled || loading
        Press(label: label ?? title, key: key, disabled: off, tip: tip, scale: 0.97, radius: r, auto: auto, expanded: expanded, onDown: onDown, action: action) { s in
            let c = colors(s)
            HStack(spacing: size == .sm ? 6 : 7) {
                if loading { Spinner() } else if let icon { Icon(icon.name, icon.size, stroke: icon.stroke) }
                if !title.isEmpty { Txt(title, font ?? (size == .sm ? 13 : size == .lg ? 14.5 : 14), weight, c.ink, lines: 1) }
                if leading { Spacer(minLength: 0) }
                if let kbd { Kbd(kbd) }
                if let iconRight { Icon(iconRight.name, iconRight.size, stroke: iconRight.stroke) }
            }
            .foregroundStyle(c.ink.color)
            .padding(.horizontal, 1 + (padding ?? (size == .sm ? 11 : 14)))
            .frame(maxWidth: block ? .infinity : nil)
            .frame(height: h)
            .box(c.fill, border: c.line, radius: r)
            .animation(Motion.quick, value: s.hover)
        }
        .compositingGroup().opacity(off ? 0.45 : 1)
        .fixedSize(horizontal: !block, vertical: true)
    }

    private func colors(_ s: PressState) -> (fill: RGBA, line: RGBA, ink: RGBA) {
        switch variant {
        case .primary: (s.hover ? pal.primaryHover : pal.primary, pal.primary, pal.onPrimary)
        case .secondary: (s.hover ? pal.active : pal.muted, .clear, pal.text)
        case .outline: (s.hover ? pal.subtle : pal.bg, s.hover ? pal.borderStrong : pal.border, pal.text)
        case .ghost: (s.hover ? pal.hover : .clear, .clear, s.hover ? pal.text : pal.text2)
        case .danger: (s.hover ? pal.dangerHover : pal.danger, pal.danger, RGBA(0xffffff))
        }
    }
}

/// Icon-only button; the label is also the tooltip.
struct IconBtn: View {
    var label: String
    var icon: Glyph
    var size: CGFloat = 32, radius: CGFloat = 8
    var shortcut: String?, side: Side = .top
    var outline = false, danger = false, done = false, disabled = false, expanded: Bool?
    var tint: RGBA?, fill: RGBA?
    var key: String?, closes = false, onDown = false, tabStop = true
    var action: () -> Void
    @Environment(\.pal) private var pal

    init(_ label: String, _ icon: Glyph, size: CGFloat = 32, radius: CGFloat = 8, shortcut: String? = nil, side: Side = .top, outline: Bool = false,
         danger: Bool = false, done: Bool = false, disabled: Bool = false, expanded: Bool? = nil, tint: RGBA? = nil, fill: RGBA? = nil, key: String? = nil,
         closes: Bool = false, onDown: Bool = false, tabStop: Bool = true, action: @escaping () -> Void) {
        (self.label, self.icon, self.size, self.radius, self.shortcut, self.side, self.outline) = (label, icon, size, radius, shortcut, side, outline)
        (self.danger, self.done, self.disabled, self.expanded, self.tint, self.fill) = (danger, done, disabled, expanded, tint, fill)
        (self.key, self.closes, self.onDown, self.tabStop, self.action) = (key, closes, onDown, tabStop, action)
    }

    var body: some View {
        Press(label: label, key: key, disabled: disabled, tip: Tip(text: label, shortcut: shortcut, side: side), scale: 0.94, radius: radius, tabStop: tabStop,
              closes: closes, expanded: expanded, onDown: onDown, action: action) { s in
            // Bins turn red under the pointer (`.icon-btn:has(.lucide-trash-2)`).
            let red = (danger || icon.name == "Trash2") && s.hover
            let ink = red ? pal.danger : done && !s.hover ? pal.goodText : s.hover || s.focus || expanded == true ? pal.text : tint ?? (outline ? pal.text2 : pal.text3)
            let bg = red ? pal.danger.alpha(0.1) : expanded == true ? pal.active : s.hover ? pal.hover : outline ? pal.bg : .clear
            ZStack {
                if done { Icon(icon.name, icon.size, stroke: icon.stroke).transition(Pop.icon) } else { Icon(icon.name, icon.size, stroke: icon.stroke, fill: fill).transition(.identity) }
            }
            .animation(Motion.quick, value: done)
            .foregroundStyle((tint != nil && !red ? tint! : ink).color)
                .frame(width: size, height: size)
                .box(bg, border: outline ? pal.border : .clear, radius: radius)
                .animation(Motion.quick, value: s.hover)
        }
        .fixedSize()
    }
}

/// A small text-only button (`.text-btn`).
struct TextBtn: View {
    var title: String
    var icon: Glyph?
    var size: CGFloat = 13, weight: CGFloat = 500
    var color: RGBA?, disabled = false, auto = false
    var padding = true, key: String?
    var action: () -> Void
    @Environment(\.pal) private var pal
    init(_ title: String, icon: Glyph? = nil, size: CGFloat = 13, weight: CGFloat = 500, color: RGBA? = nil, disabled: Bool = false, auto: Bool = false,
         padding: Bool = true, key: String? = nil, action: @escaping () -> Void) {
        (self.title, self.icon, self.size, self.weight, self.color, self.disabled, self.auto, self.padding, self.key, self.action) = (title, icon, size, weight, color, disabled, auto, padding, key, action)
    }
    var body: some View {
        Press(label: title, key: key, disabled: disabled, radius: 6, auto: auto, action: action) { s in
            let ink = s.hover ? pal.text : color ?? pal.text2
            HStack(spacing: 6) {
                if let icon { Icon(icon.name, icon.size, stroke: icon.stroke) }
                Txt(title, size, weight, ink, lines: 1)
            }
            .foregroundStyle(ink.color)
            .padding(.horizontal, padding ? 6 : 0).padding(.vertical, padding ? 4 : 0)
            .box(s.fill(pal, pal.hover), radius: 6)
            .animation(Motion.quick, value: s.hover)
        }
        .fixedSize()
        .opacity(disabled ? 0.5 : 1)
        // The box hangs out of the line, as its negative margin does.
        .padding(.horizontal, padding ? -6 : 0).padding(.vertical, padding ? -4 : 0)
    }
}

struct Spinner: View {
    var size: CGFloat = 16
    var body: some View {
        TimelineView(.animation) { t in
            Canvas { ctx, box in
                let k = box.width / 24
                ctx.scaleBy(x: k, y: k)
                ctx.translateBy(x: 12, y: 12)
                ctx.rotate(by: .degrees(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8 * 360))
                ctx.stroke(Path(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18)), with: .style(.foreground.opacity(0.2)), lineWidth: 3)
                ctx.stroke(Path { $0.addArc(center: .zero, radius: 9, startAngle: .zero, endAngle: .degrees(-90), clockwise: true) }, with: .foreground, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Loading")
    }
}

/// A shortcut as one soft key cap, "⌘⇧L" with a little room between the keys.
struct Kbd: View {
    var combo: String
    var tooltip = false
    @Environment(\.pal) private var pal
    init(_ combo: String, tooltip: Bool = false) { (self.combo, self.tooltip) = (combo, tooltip) }
    var parts: [String] {
        var out: [String] = [], rest = Substring(combo)
        while rest.count > 1, let c = rest.first, "⌘⇧⌥⌃".contains(c) { out.append(String(c)); rest = rest.dropFirst() }
        return out + [String(rest)]
    }
    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, k in
                Txt(k, tooltip ? 11 : 11.5, 500, tooltip ? pal.tooltipText.alpha(0.75) : pal.text3, lh: 1, tabular: true).fixedSize()
            }
        }
        .padding(.horizontal, tooltip ? 5 : 6)
        .frame(minWidth: 20).frame(height: tooltip ? 18 : 20)
        .box(tooltip ? pal.tooltipText.alpha(0.16) : pal.text.alpha(0.07), radius: tooltip ? 5 : 6)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Copied: the check pops in where the icon was, the word slides up beside it (`icon-pop`, `label-in`).
enum Pop {
    static var icon: AnyTransition { arrive(.scale(scale: 0.6), 0.26) }
    static var word: AnyTransition { arrive(.offset(y: 3), 0.25) }
    private static func arrive(_ from: AnyTransition, _ seconds: Double) -> AnyTransition {
        Motion.reduced ? .identity : .asymmetric(insertion: from.combined(with: .opacity).animation(Motion.ease(seconds)), removal: .identity)
    }
}

struct CopyBtn: View {
    var label: String
    var size: CGFloat = 32
    var copy: () async -> Bool
    @State private var done = false
    @State private var timer: Task<Void, Never>?
    init(_ label: String, size: CGFloat = 32, copy: @escaping () async -> Bool) { (self.label, self.size, self.copy) = (label, size, copy) }
    var body: some View {
        IconBtn(done ? "Copied" : label, done ? Glyph("Check", 16, 2.4) : Glyph("Copy", 16), size: size, done: done) {
            Task {
                guard await copy() else { return }
                done = true
                timer?.cancel()
                timer = Task { try? await Task.sleep(for: .seconds(1.5)); if !Task.isCancelled { done = false } }
            }
        }
        .onDisappear { timer?.cancel() }
    }
}

// ---------------------------------------------------------------- identity

enum CategoryColors {
    static let all: [(name: String, color: RGBA)] = [
        ("gray", RGBA(0x737373)), ("red", RGBA(0xdc2626)), ("orange", RGBA(0xea580c)), ("amber", RGBA(0xd97706)), ("yellow", RGBA(0xca8a04)),
        ("lime", RGBA(0x65a30d)), ("green", RGBA(0x16a34a)), ("teal", RGBA(0x0d9488)), ("cyan", RGBA(0x0891b2)), ("blue", RGBA(0x2563eb)),
        ("indigo", RGBA(0x4f46e5)), ("violet", RGBA(0x7c3aed)), ("pink", RGBA(0xdb2777)), ("rose", RGBA(0xe11d48)),
    ]
    static func named(_ n: String?) -> RGBA? { n.flatMap { n in all.first { $0.name == n }?.color } }
}

struct FolderIcon: View {
    var color: String?
    var size: CGFloat = 16
    var body: some View {
        if let c = CategoryColors.named(color) { Icon("Folder", size, color: c, fill: c.alpha(0.2)) } else { Icon("Folder", size) }
    }
}

enum ItemImages {
    private static let cache = NSCache<NSString, NSImage>()
    static func image(_ dataURL: String) -> NSImage? {
        if let i = cache.object(forKey: dataURL as NSString) { return i }
        guard let comma = dataURL.firstIndex(of: ","), let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])), let image = NSImage(data: data) else { return nil }
        cache.setObject(image, forKey: dataURL as NSString)
        return image
    }
}

/// The item's picture, or a tile with its first letter.
struct Monogram: View {
    enum Size { case sm, md, lg, editor }
    var title: String
    var icon: String
    var size: Size = .md
    @Environment(\.pal) private var pal

    var body: some View {
        let (box, radius, font): (CGFloat, CGFloat, CGFloat) = switch size {
            case .sm: (28, 8, 12.5); case .md: (36, 10, 15); case .lg: (56, 14, 23); case .editor: (44, 12, 23) }
        let tint = icon.hasPrefix("tint:") ? CategoryColors.named(String(icon.dropFirst(5))) : nil
        let image = icon.isEmpty || icon == "none" || tint != nil ? nil : ItemImages.image(icon)
        let letter = title.unicodeScalars.first { $0.properties.isAlphabetic || $0.properties.numericType != nil }.map { String($0).uppercased() } ?? "?"
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: box - 2, height: box - 2)
                    .clipShape(RoundedRectangle(cornerRadius: radius - 1))
            } else {
                Txt(letter, font, 600, tint ?? pal.text2, lh: 1).fixedSize()
            }
        }
        .frame(width: box, height: box)
        .box(image != nil ? pal.bg : tint?.oklab(0.14, pal.bg) ?? pal.subtle, border: tint?.alpha(0.28) ?? pal.border, radius: radius)
        .accessibilityHidden(true)
    }
}

/// Monospace secret with muted symbols, so look-alikes are easier to tell apart.
func secretText(_ value: String, base: RGBA, _ p: Palette) -> Text {
    // One attributed string: nested `Text + Text` overflows the stack on a long key or certificate.
    var out = AttributedString(), run = "", tone: RGBA?
    func flush() { if let tone { var a = AttributedString(run); a.foregroundColor = tone.color; out.append(a) }; run = "" }
    for ch in value {
        let next = ch.isASCII && ch.isNumber ? p.text : ch.isLetter ? base : p.text3
        if next != tone { flush(); tone = next }
        run.append(ch)
    }
    flush()
    return Text(out)
}

struct Badge: View {
    var text: String
    var tone: RGBA = RGBA(0x737373)
    var icon: AnyView?
    var height: CGFloat = 22, font: CGFloat = 12
    @Environment(\.pal) private var pal
    static let good = RGBA(0x16a34a), warn = RGBA(0xd97706), bad = RGBA(0xdc2626)
    var body: some View {
        let ink = tone.oklab(0.7, pal.badgeInk)
        HStack(spacing: 5) {
            icon
            Txt(text, font, 500, ink, lines: 1)
        }
        .foregroundStyle(ink.color)
        .padding(.horizontal, 8).frame(height: height)
        .box(tone.alpha(pal.dark ? 0.22 : 0.14), radius: 7)
        .fixedSize()
    }
}

struct EmptyState<Extra: View>: View {
    var icon: Glyph?
    var title: String
    @ViewBuilder var extra: Extra
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(spacing: 6) {
            if let icon {
                Icon(icon.name, icon.size, stroke: icon.stroke).foregroundStyle(pal.text2.color).frame(width: 44, height: 44)
                    .box(pal.bg, border: pal.border, radius: 12).padding(.bottom, 8)
            }
            Heading(title, 15)
            extra
        }
        .padding(.horizontal, 24).padding(.vertical, 48)
        .frame(maxWidth: .infinity)
    }
}

// ---------------------------------------------------------- switch, radios

struct Switch: View {
    var label: String
    var on: Bool
    var disabled = false
    var key: String?
    var change: (Bool) -> Void
    @Environment(\.pal) private var pal
    init(_ label: String, on: Bool, disabled: Bool = false, key: String? = nil, change: @escaping (Bool) -> Void) {
        (self.label, self.on, self.disabled, self.key, self.change) = (label, on, disabled, key, change)
    }
    var body: some View {
        let off = pal.text.srgb(0.09, pal.bg)
        Press(label: label, key: key, disabled: disabled, radius: 14, action: { change(!on) }) { s in
            Circle().fill((on ? pal.bg : pal.text.srgb(0.19, off)).color).brightness(s.down ? -0.08 : 0).frame(width: 22, height: 22).padding(3)
                .frame(width: 50, height: 28, alignment: .leading)
                .offset(x: on ? 22 : 0)
                .background(Capsule().fill((on ? pal.text : off).color))
                .animation(Motion.smooth, value: on)
        }
        .fixedSize()
        .opacity(disabled ? 0.5 : 1)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(on ? "on" : "off")
    }
}

/// Tabs-style radio group; the pill slides to the chosen option. Arrow keys choose, Tab leaves.
struct Segmented<T: Hashable>: View {
    var label: String
    var options: [(value: T, label: String)]
    var value: T
    var small = false, block = false, tight = false
    var icons: [String]?
    var change: (T) -> Void
    @Environment(\.pal) private var pal
    @Namespace private var space
    init(_ label: String, _ options: [(value: T, label: String)], value: T, small: Bool = false, block: Bool = false, tight: Bool = false, icons: [String]? = nil, change: @escaping (T) -> Void) {
        (self.label, self.options, self.value, self.small, self.block, self.tight, self.icons, self.change) = (label, options, value, small, block, tight, icons, change)
    }
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                let on = o.value == value
                Press(label: o.label, key: "seg:\(label):\(i)", radius: 9, tabStop: on || (i == 0 && !options.contains { $0.value == value }), selected: on,
                      keys: { k in
                          let step = ["ArrowRight": 1, "ArrowDown": 1, "ArrowLeft": -1, "ArrowUp": -1][k.key]
                          guard let step else { return false }
                          let next = (i + step + options.count) % options.count
                          change(options[next].value)
                          focusControl("seg:\(label):\(next)", visible: true)
                          return true
                      }, action: { change(o.value) }) { s in
                    let ink = on || s.down ? pal.text : s.hover ? pal.text2 : pal.text3
                    HStack(spacing: 6) { if let icons { Icon(icons[i], 14).foregroundStyle(ink.color) }; Txt(o.label, small ? 12.5 : 13, 550, ink, lines: 1).fixedSize() }
                        .padding(.horizontal, tight ? 7 : small ? 10 : 12)
                        .frame(maxWidth: block ? .infinity : nil).frame(height: small ? 28 : 32)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 9, style: .circular).fill((pal.dark ? pal.active : pal.bg).color)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .circular).inset(by: -1).fill(pal.border.color))
                                    .matchedGeometryEffect(id: "pill", in: space)
                            }
                        }
                        .animation(Motion.reduced ? nil : .linear(duration: 0.15), value: s.hover)
                }
            }
        }
        .animation(Motion.quick, value: value)
        .padding(3)
        .frame(maxWidth: block ? .infinity : nil)
        .box(pal.muted, radius: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

// ------------------------------------------------------------- small helpers

/// `motion.ts` collapse: height and opacity together, 0.24 s; the content goes once closed.
struct Reveal<Content: View>: View {
    var open: Bool
    @ViewBuilder var content: Content
    @State private var mounted: Bool
    @State private var height: CGFloat = 0
    @State private var settled: Bool
    /// Counts the turns, so the end of one that was interrupted doesn't end the next.
    @State private var turn = 0
    init(_ open: Bool, @ViewBuilder content: () -> Content) { self.open = open; self.content = content(); _mounted = State(initialValue: open); _settled = State(initialValue: open) }
    var body: some View {
        VStack(spacing: 0) {
            if mounted {
                content.fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                        if settled || height == 0 { withAnimation(settled ? nil : Motion.reveal) { height = h } } else { height = h }
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: settled && open ? nil : open ? height : 0, alignment: .top)
        .opacity(open && (settled || height > 0) ? 1 : 0)
        .clipShape(Rectangle().inset(by: -4))
        .animation(Motion.reveal, value: open)
        .onChange(of: open) { _, now in
            if now { mounted = true } else { settled = false }
            turn += 1
            let mine = turn
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { if mine == turn { if now { settled = true } else { mounted = false; height = 0 } } }
        }
    }
}

/// `AnimatePresence mode="wait"` with `fade`: out in 0.1 s, then in over 0.15 s.
struct Swap<Content: View>: View {
    var id: AnyHashable
    var alignment: Alignment = .center
    @ViewBuilder var content: Content
    init(_ id: AnyHashable, alignment: Alignment = .center, @ViewBuilder content: () -> Content) { (self.id, self.alignment, self.content) = (id, alignment, content()) }
    var body: some View {
        ZStack(alignment: alignment) {
            content.id(id).transition(.asymmetric(insertion: .opacity.animation(Motion.fade(0.15).delay(0.1)), removal: .opacity.animation(Motion.fade(0.1))))
        }
        .animation(Motion.fade(0.15), value: id)
    }
}

struct FormError: View {
    var text: String
    var center = false
    @Environment(\.pal) private var pal
    init(_ t: String, center: Bool = false) { (text, self.center) = (t, center) }
    var body: some View { Txt(text, 13, 500, pal.dangerText, align: center ? .center : .leading).frame(maxWidth: .infinity, alignment: center ? .center : .leading) }
}

/// One line of a `.checklist`.
struct CheckLine: View {
    var text: String
    var ok = false, bad = false
    var zoom: CGFloat = 1
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 9 * zoom) {
            Circle().fill((ok ? pal.good : .clear).color)
                .overlay { Circle().strokeBorder((ok ? pal.good : bad ? pal.danger : pal.borderStrong).color, lineWidth: 1.5) }
                .overlay { if ok { Icon("Check", 9 * zoom, stroke: 4, color: RGBA(0xffffff)) } }
                .frame(width: 16 * zoom, height: 16 * zoom)
            Txt(text, 13 * zoom, 400, bad ? pal.dangerText : ok ? pal.text : pal.text3)
        }
        .animation(Motion.reduced ? nil : .easeInOut(duration: 0.2), value: ok)
        .accessibilityElement(children: .combine)
        .accessibilityValue(ok ? "Done" : "Not yet")
    }
}

/// `.tile-icon`
struct TileIcon: View {
    var icon: Glyph
    @Environment(\.pal) private var pal
    init(_ i: Glyph) { icon = i }
    var body: some View {
        Icon(icon.name, icon.size, stroke: icon.stroke).foregroundStyle(pal.text2.color).frame(width: 36, height: 36).box(pal.subtle, border: pal.border, radius: 10)
    }
}

/// Focuses the page's `autoFocus` control once it's on screen.
struct AutoFocus: ViewModifier {
    var delay: Double
    @Environment(\.layerID) private var layer
    func body(content: Content) -> some View {
        content.onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let c = FocusCenter.shared
            // A field that took the focus as it appeared keeps it: the first one found may belong to the screen fading out.
            if c.layers.last == layer, c.current?.auto != true, let a = c.ordered(layer).first(where: \.auto) { c.focus(a) }
        } }
    }
}
extension View { func autoFocus(after: Double = 0.02) -> some View { modifier(AutoFocus(delay: after)) } }

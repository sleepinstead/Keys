import SwiftUI

// -------------------------------------------------------------------- menu

struct MenuItem {
    var label: String
    var icon: AnyView?
    var danger = false, checked: Bool?, shortcut: String?, separator = false, disabled = false
    var action: () -> Void
    init(_ label: String, icon: Glyph? = nil, view: AnyView? = nil, danger: Bool = false, checked: Bool? = nil, shortcut: String? = nil, separator: Bool = false, disabled: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.icon = view ?? icon.map { AnyView(Icon($0.name, $0.size, stroke: $0.stroke)) }
        (self.danger, self.checked, self.shortcut, self.separator, self.disabled, self.action) = (danger, checked, shortcut, separator, disabled, action)
    }
}

/// Matches typed letters to labels, as menus and selects do; forgets after 0.75 s.
final class Typeahead {
    private var typed = "", at = Date.distantPast
    func match(_ key: String, _ labels: [String], from: Int?) -> Int? {
        if Date().timeIntervalSince(at) > 0.75 { typed = "" }
        at = Date()
        typed += key.lowercased()
        let same = Set(typed).count == 1, want = same ? String(typed.prefix(1)) : typed
        let start = (from ?? -1) + (same ? 1 : 0)
        for i in 0 ..< labels.count { let j = (max(0, start) + i) % labels.count; if labels[j].lowercased().hasPrefix(want) { return j } }
        return nil
    }
}

struct MenuList: View {
    var label: String
    var items: [MenuItem]
    var heading: String?
    /// Colour swatches under the items (the editor's icon menu).
    var swatches: Swatches?
    var width: CGFloat?
    var anchor: CGRect
    /// The control that gets the focus back when the menu closes by a choice or a key.
    var from: CGPoint?
    var close: () -> Void
    @State private var at: Int?
    @State private var typeahead = Typeahead()
    @State private var rows = RowBox()
    @Environment(\.pal) private var pal
    @Environment(\.shown) private var shown

    private var count: Int { items.count + (swatches?.all.count ?? 0) }
    private func enabled(_ i: Int) -> Bool { i >= items.count || !items[i].disabled }
    private func choose(_ i: Int) {
        guard enabled(i) else { return }
        leave()
        if i < items.count { items[i].action() } else { swatches?.choose(i - items.count) }
    }
    private func leave() {
        close()
        if let from { FocusCenter.shared.focusUnder(from) }
    }
    private func step(_ by: Int) {
        guard count > 0 else { return }
        var i = at ?? (by > 0 ? -1 : count)
        for _ in 0 ..< count { i = (i + by + count) % count; if enabled(i) { at = i; return } }
    }

    var body: some View {
        FitScroll {
            VStack(alignment: .leading, spacing: 0) {
                if let heading { Txt(heading, 12, 500, pal.text4).padding(EdgeInsets(top: 6, leading: 9, bottom: 4, trailing: 9)) }
                ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                    if item.separator { pal.border.color.frame(height: 1).padding(.vertical, 5).padding(.horizontal, -5) }
                    row(i, item)
                }
                if let swatches { grid(swatches) }
            }
            .padding(5)
        }
        .frame(minWidth: width ?? 200, maxWidth: width ?? 320)
        .fixedSize(horizontal: true, vertical: false)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .box(pal.bg, border: pal.border, radius: 14, shadow: pal.shadowLG)
        .onPressOutside(except: anchor.width > 0 ? anchor : nil, close)
        .picksRows(rows, over: { at = $0 }) { if shown { choose($0) } }
        .onKeys { k in
            guard shown else { return false }
            if k.cmd { return false }
            switch k.key {
            case "ArrowDown": step(1)
            case "ArrowUp": step(-1)
            case "ArrowRight" where (at ?? 0) >= items.count: step(1)
            case "ArrowLeft" where (at ?? 0) >= items.count: step(-1)
            case "Home": at = nil; step(1)
            case "End": at = nil; step(-1)
            case "Enter", " ": if let at { choose(at) }
            case "Escape": leave()
            case "Tab": leave(); return false
            default: if k.key.count == 1, let i = typeahead.match(k.key, items.map(\.label), from: at), enabled(i) { at = i }
            }
            return true
        }
        .onAppear { if FocusCenter.shared.keyboard { at = items.firstIndex { $0.checked == true }; if at == nil { step(1) } } }
        .modifier(PopMotion(anchor: anchor)).modifier(Veil())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func row(_ i: Int, _ item: MenuItem) -> some View {
        let on = at == i && !item.disabled
        return HStack(spacing: 10) {
            if let icon = item.icon { icon.foregroundStyle((item.danger ? pal.dangerText : pal.text3).color) }
            Txt(item.label, 13.5, 500, item.danger ? pal.dangerText : pal.text).frame(maxWidth: .infinity, alignment: .leading)
            if let s = item.shortcut { Kbd(s) }
            if item.checked == true { Icon("Check", 15).foregroundStyle(pal.text.color) }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .frame(minHeight: 34)
        .box(on ? (item.danger ? pal.dangerSoft : pal.hover) : .clear, radius: 9)
        .opacity(item.disabled ? 0.45 : 1)
        .contentShape(Rectangle())
        .hover(Binding { at == i } set: { now in if now { at = i } else if at == i { at = nil } })
        .menuRow(rows, i)
        .background(AuditMark(label: item.label))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.label)
        .accessibilityAddTraits(item.checked == true ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { choose(i) }
    }

    private func grid(_ s: Swatches) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
            ForEach(Array(s.all.enumerated()), id: \.offset) { i, c in
                Swatch(color: c.color, size: 20, on: s.selected == i, highlighted: at == items.count + i, label: c.label) { choose(items.count + i) }
            }
        }
        .padding(EdgeInsets(top: 10, leading: 8, bottom: 6, trailing: 8))
        .lineAbove(pal.border)
        .padding(.top, 5)
    }
}

struct Swatches {
    var all: [(label: String, color: RGBA?)]
    var selected: Int?
    var choose: (Int) -> Void
}

/// A round colour choice; nil is "none", a slashed circle.
struct Swatch: View {
    var color: RGBA?
    var size: CGFloat
    var on: Bool
    var highlighted = false
    var label: String
    var action: () -> Void
    @State private var hover = false
    @Environment(\.pal) private var pal
    private struct Dip: ButtonStyle {
        func makeBody(configuration c: Configuration) -> some View {
            c.label.scaleEffect(c.isPressed && !Motion.reduced ? 0.94 : 1).animation(c.isPressed ? .easeOut(duration: 0.08) : Motion.smooth, value: c.isPressed)
        }
    }
    var body: some View {
        Button(action: action) { dot }.buttonStyle(Dip())
            .hover($hover)
            .help(label)
            .background(AuditMark(label: label))
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
    }
    private var dot: some View {
        Circle().fill((color ?? pal.bg).color)
            .overlay {
                if color == nil {
                    Path { p in p.move(to: CGPoint(x: 0, y: size)); p.addLine(to: CGPoint(x: size, y: 0)) }.stroke(pal.text4.color, lineWidth: 2).clipShape(Circle())
                    Circle().strokeBorder(pal.borderStrong.color, lineWidth: 1.5)
                }
            }
            .frame(width: size, height: size)
            .background { if on || highlighted { Circle().inset(by: -4).fill((highlighted ? pal.text3 : color ?? pal.text4).color).overlay(Circle().inset(by: -2).fill(pal.bg.color)) } }
            .scaleEffect(hover && !Motion.reduced ? 1.15 : 1)
            .animation(Motion.smooth, value: hover)
            .contentShape(Circle())
    }
}

extension View {
    /// A menu below this view. The trigger toggles `shown` as it's pressed.
    func menu(_ shown: Binding<Bool>, _ label: String, align: Align = .end, heading: String? = nil, swatches: Swatches? = nil, items: @escaping () -> [MenuItem]) -> some View {
        layer(shown.wrappedValue) { r in
            Placement(anchor: r, align: align) {
                MenuList(label: label, items: items(), heading: heading, swatches: swatches, anchor: r, from: CGPoint(x: r.midX, y: r.midY)) { shown.wrappedValue = false }
            }
        }
    }

    /// A menu where the pointer is.
    func contextMenu(at point: Binding<CGPoint?>, _ label: String, items: @escaping () -> [MenuItem]) -> some View {
        layer(point.wrappedValue != nil) { _ in
            let r = CGRect(origin: point.wrappedValue ?? .zero, size: .zero)
            ContextPlace(rect: r) { rect in
                Placement(anchor: rect, align: .start, offset: 0) {
                    MenuList(label: label, items: items(), width: 224, anchor: rect, from: rect.origin) { point.wrappedValue = nil }
                }
            }
        }
    }
}
/// Remembers where the menu opened, so it stays put while it fades out.
private struct ContextPlace<C: View>: View {
    var rect: CGRect
    @ViewBuilder var content: (CGRect) -> C
    @State private var first: CGRect?
    var body: some View { content(first ?? rect).onAppear { first = rect } }
}

// ------------------------------------------------------------------ select

struct Select<T: Hashable>: View {
    var label: String
    var options: [(value: T, label: String)]
    var value: T
    var block = false, height: CGFloat = 38
    /// The settings rows' size: 32 high, 13 px, at least 108 wide.
    var compact = false
    var key: String?
    var change: (T) -> Void
    @State private var open = false
    @State private var hover = false
    @State private var typeahead = Typeahead()
    @Environment(\.pal) private var pal
    init(_ label: String, _ options: [(value: T, label: String)], value: T, block: Bool = false, height: CGFloat = 38, compact: Bool = false, key: String? = nil, change: @escaping (T) -> Void) {
        (self.label, self.options, self.value, self.block, self.height, self.compact, self.key, self.change) = (label, options, value, block, compact ? 32 : height, compact, key, change)
    }
    var body: some View {
        let current = options.first { $0.value == value } ?? options.first
        Press(label: label, key: key, radius: compact ? 8 : 10, ring: false, expanded: open, onDown: true, keys: { k in
            if k.key == "ArrowDown" || k.key == "ArrowUp" { open = true; return true }
            if k.key.count == 1, let i = typeahead.match(k.key, options.map(\.label), from: options.firstIndex { $0.value == value }) { change(options[i].value); return true }
            return false
        }, action: { open.toggle() }) { s in
            HStack(spacing: 10) {
                Txt(current?.label ?? "", compact ? 13 : 13.5, lines: 1)
                if block || compact { Spacer(minLength: 0) }
                Icon("ChevronDown", 14).foregroundStyle(pal.text4.color).rotationEffect(.degrees(open ? 180 : 0)).animation(Motion.ease(0.2), value: open)
            }
            .padding(.leading, compact ? 12 : 11).padding(.trailing, compact ? 11 : 10)
            .frame(minWidth: compact ? 108 : nil, maxWidth: block ? .infinity : nil).frame(height: height)
            .box(s.down ? pal.active : pal.bg, border: open || s.focus ? pal.text3 : s.hover ? pal.borderStrong : pal.border, radius: compact ? 8 : 10)
            .animation(Motion.quick, value: s.hover)
            .animation(Motion.quick, value: open)
        }
        .fixedSize(horizontal: !block, vertical: true)
        .accessibilityValue(current?.label ?? "")
        .layer(open) { r in
            Placement(anchor: r, align: .start) {
                SelectList(label: label, options: options.map(\.label), selected: options.firstIndex { $0.value == value }, anchor: r) { i in change(options[i].value) } close: { open = false }
            }
        }
    }
}

private struct SelectList: View {
    var label: String
    var options: [String]
    var selected: Int?
    var anchor: CGRect
    var choose: (Int) -> Void
    var close: () -> Void
    @State private var at: Int?
    @State private var typeahead = Typeahead()
    @State private var rows = RowBox()
    @Environment(\.pal) private var pal
    @Environment(\.shown) private var shown
    var body: some View {
        ScrollViewReader { scroll in
            FitScroll(max: 320) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                        HStack(spacing: 8) {
                            ZStack { if i == selected { Icon("Check", 14, stroke: 2.4) } }.frame(width: 16)
                            Txt(o, 13.5, i == selected ? 550 : 400).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .foregroundStyle(pal.text.color)
                        .padding(EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 12))
                        .frame(minHeight: 32)
                        .box(at == i ? pal.muted : .clear, radius: 9)
                        .contentShape(Rectangle())
                        .hover(Binding { at == i } set: { if $0 { at = i } })
                        .menuRow(rows, i)
                        .background(AuditMark(label: o))
                        .id(i)
                        .accessibilityElement(children: .ignore).accessibilityLabel(o)
                        .accessibilityAddTraits(i == selected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { close(); choose(i) }
                    }
                }
            }
            .onChange(of: at) { _, i in if FocusCenter.shared.keyboard, let i { scroll.scrollTo(i) } }
            .onAppear { at = selected; if let selected { scroll.scrollTo(selected, anchor: .center) } }
        }
        .padding(5)
        .frame(minWidth: max(160, anchor.width))
        .fixedSize(horizontal: true, vertical: false)
        .box(pal.bg, border: pal.border, radius: 14, shadow: pal.shadowLG)
        .onPressOutside(except: anchor, close)
        .picksRows(rows, over: { at = $0 }) { if shown { close(); choose($0) } }
        .onKeys { k in
            guard shown, !k.cmd else { return false }
            let n = options.count
            switch k.key {
            case "ArrowDown": at = min(n - 1, (at ?? -1) + 1)
            case "ArrowUp": at = max(0, (at ?? n) - 1)
            case "Home": at = 0
            case "End": at = n - 1
            case "Enter", " ": close(); if let at { choose(at) }
            case "Escape": close()
            case "Tab": close(); return false
            default: if k.key.count == 1, let i = typeahead.match(k.key, options, from: at) { at = i }
            }
            return true
        }
        .modifier(PopMotion(anchor: anchor)).modifier(Veil())
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

// ----------------------------------------------------------- folder colours

/// The popover with a folder's colours: 7 across, arrow keys move, None clears.
struct ColorPopover: View {
    var label: String
    var value: String?
    var anchor: CGRect
    var change: (String?) -> Void
    var close: () -> Void
    @State private var at: Int?
    @Environment(\.pal) private var pal
    @Environment(\.shown) private var shown
    var body: some View {
        let all = CategoryColors.all
        VStack(spacing: 10) {
            HStack {
                Txt("Folder colour", 12, 500, pal.text3)
                Spacer(minLength: 0)
                TextBtn("None", size: 12, weight: value == nil ? 600 : 500, color: value == nil ? pal.text : nil) { change(nil); close() }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7), spacing: 8) {
                ForEach(Array(all.enumerated()), id: \.offset) { i, c in
                    Swatch(color: c.color, size: 22, on: value == c.name, highlighted: at == i, label: c.name.capitalized) { change(c.name); close() }
                }
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .frame(width: 236)
        .box(pal.bg, border: pal.border, radius: 14, shadow: pal.shadowLG)
        .onPressOutside(except: anchor, close)
        .onKeys { k in
            guard shown, !k.cmd else { return false }
            let step = ["ArrowRight": 1, "ArrowLeft": -1, "ArrowDown": 7, "ArrowUp": -7][k.key]
            if let step { let i = ((at ?? all.firstIndex { $0.name == value } ?? -1) + step + all.count) % all.count; at = i; change(all[i].name); return true }
            if k.key == "Escape" || k.key == "Enter" || k.key == " " { close(); return true }
            return true
        }
        .onAppear { if FocusCenter.shared.keyboard { at = all.firstIndex { $0.name == value } ?? 0 } }
        .modifier(PopMotion(anchor: anchor)).modifier(Veil())
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

// ------------------------------------------------------------------ dialog

/// Lets the audit script find things that aren't buttons.
struct AuditMark: View {
    var label: String
    var body: some View {
        #if KEYS_AUDIT
        Focusable(state: FocusState2(), label: label, enabled: false)
        #else
        EmptyView()
        #endif
    }
}

/// As tall as its content wants, up to a limit (`max-height`), or exactly `height`.
struct FitHeight: Layout {
    var width: CGFloat, height: CGFloat?, limit: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: width, height: height ?? min(limit, subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)).height ?? 0))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: b.origin, proposal: ProposedViewSize(b.size))
    }
}

enum DialogPlace { case center, right, palette }

/// The dimmed layer and the panel on it. Esc and clicks outside go through `onClose`.
struct DialogLayer<Panel: View>: View {
    var place: DialogPlace = .center
    var width: CGFloat = 460
    var height: CGFloat?
    var maxHeight: CGFloat = 760, maxShare: CGFloat = 0.86
    var label: String
    var onClose: () -> Void
    var returnFocus: String?
    var onEnter: (() -> Void)?
    /// The editor keeps its size as a sheet in a narrow window.
    var ownSize = false
    @ViewBuilder var panel: Panel
    @State private var id = FocusCenter.shared.newLayer()
    @State private var back: FocusAnchor?
    @Environment(\.layerID) private var parent
    @Environment(\.pal) private var pal
    @Environment(\.shown) private var shown
    @Environment(\.narrow) private var narrow
    @Environment(\.windowSize) private var win

    var body: some View {
        let sheet = narrow && place == .center, square = narrow && place != .right, still = Motion.reduced
        let pad: CGFloat = sheet ? 0 : place == .right ? 14 : 16
        let w = sheet && !ownSize ? win.width : min(narrow && place == .palette ? .infinity : width, win.width - 2 * pad)
        let limit = sheet && !ownSize || narrow && place == .palette ? min(win.height * 0.92, win.height - (Chrome.shared.full ? 24 : 52)) : place == .palette ? min(540, win.height * 0.76) : place == .right ? win.height - 28 : min(win.height * maxShare, maxHeight)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: square ? 0 : 18, bottomTrailingRadius: square ? 0 : 18, topTrailingRadius: 18, style: .circular)
        ZStack(alignment: sheet ? .bottom : place == .right ? .trailing : place == .palette ? .top : .center) {
            // A dialog opened from another one doesn't dim it again, as Base UI's nested dialogs.
            (parent > 0 ? .clear : pal.overlay.color).contentShape(Rectangle()).onTapGesture(perform: onClose)
                .opacity(shown ? 1 : 0).animation(Motion.fade(0.18), value: shown)
                .accessibilityHidden(true)
            FitHeight(width: w, height: place == .right ? limit : height.map { min($0, limit) }, limit: limit) { panel.frame(maxHeight: place == .right || height != nil ? .infinity : nil, alignment: .top) }
                .background(pal.bg.color)
                .clipShape(shape)
                .overlay { shape.strokeBorder(pal.border.color, lineWidth: 1).allowsHitTesting(false) }
                .background { BoxShadow(layers: pal.shadowLG, radius: 18) }
                .contentShape(Rectangle())
                .onTapGesture {}
                .padding(pad)
                .padding(.top, place == .palette ? (narrow ? (Chrome.shared.full ? 12 : 40) : min(win.height * 0.14, 120)) - pad : 0)
                .scaleEffect(shown || still || place == .right ? 1 : 0.98)
                .offset(x: place == .right && !shown && !still ? w : 0, y: place != .right && !shown && !still ? 6 : 0)
                .opacity(shown ? 1 : 0)
                .animation(Motion.fade(0.22), value: shown)
                .accessibilityElement(children: .contain).accessibilityLabel(label).accessibilityAddTraits(.isModal)
        }
        .frame(width: win.width, height: win.height)
        .environment(\.layerID, id)
        .layerHost()
        .onKeys { k in
            guard shown else { return false }
            if k.key == "Escape" { onClose(); return true }
            if k.cmd, k.key == "Enter", let onEnter { onEnter(); return true }
            return false
        }
        .onAppear {
            let c = FocusCenter.shared
            back = c.current
            c.open(id)
            DispatchQueue.main.async {
                guard c.layers.last == id else { return }
                let all = c.ordered(id)
                if let a = all.first(where: \.auto) ?? all.first(where: { !$0.closes }) { c.focus(a) } else { c.blur() }
            }
        }
        .onChange(of: shown) { _, now in if !now { leave() } }
        .onDisappear { leave() }
    }

    private func leave() {
        let c = FocusCenter.shared
        guard c.layers.contains(id) else { return }
        c.close(id)
        if let back, back.window != nil, back.scope == c.layers.last, back.enabled { c.focus(back) } else if let returnFocus { focusControl(returnFocus) } else { c.blur() }
    }
}

/// A dialog's usual parts: header with title and close button, scrolling body, footer.
struct Dialog<Content: View, Foot: View>: View {
    var title: String
    var description: String?
    var width: CGFloat = 460
    var height: CGFloat?
    var hideClose = false
    /// Content that brings its own scrolling body and footer.
    var bare = false
    var maxShare: CGFloat = 0.86, maxHeight: CGFloat = 760
    var headBottom: CGFloat?
    var bodyPadding = EdgeInsets(top: 18, leading: 22, bottom: 22, trailing: 22)
    var footPadding = EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
    var returnFocus: String?
    var onEnter: (() -> Void)?
    var onClose: () -> Void
    var hasFoot = true, hasBody = true
    var content: Content
    var foot: Foot
    @Environment(\.pal) private var pal

    init(_ title: String, description: String? = nil, width: CGFloat = 460, height: CGFloat? = nil, hideClose: Bool = false, bare: Bool = false,
         maxShare: CGFloat = 0.86, maxHeight: CGFloat = 760, headBottom: CGFloat? = nil,
         bodyPadding: EdgeInsets = EdgeInsets(top: 18, leading: 22, bottom: 22, trailing: 22), footPadding: EdgeInsets = EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14),
         returnFocus: String? = nil, onEnter: (() -> Void)? = nil, onClose: @escaping () -> Void, @ViewBuilder content: () -> Content, @ViewBuilder foot: () -> Foot) {
        (self.title, self.description, self.width, self.height, self.hideClose, self.bare, self.maxShare, self.maxHeight) = (title, description, width, height, hideClose, bare, maxShare, maxHeight)
        (self.headBottom, self.bodyPadding, self.footPadding, self.returnFocus, self.onEnter, self.onClose) = (headBottom, bodyPadding, footPadding, returnFocus, onEnter, onClose)
        (self.content, self.foot) = (content(), foot())
        hasFoot = Foot.self != EmptyView.self
        hasBody = Content.self != EmptyView.self
    }

    var body: some View {
        DialogLayer(width: width, height: height, maxHeight: maxHeight, maxShare: maxShare, label: title, onClose: onClose, returnFocus: returnFocus, onEnter: onEnter, ownSize: bare) {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Heading(title, 17)
                        if let description { Txt(description, 14, 400, pal.text3, lh: 1.5) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !hideClose { IconBtn("Close", Glyph("X", 17), shortcut: "Esc", closes: true, action: onClose) }
                }
                .padding(EdgeInsets(top: 20, leading: 22, bottom: headBottom ?? (width == 420 ? 20 : 0), trailing: 16))
                if bare { content } else if hasBody {
                    FitScroll { content.padding(bodyPadding).frame(maxWidth: .infinity, alignment: .leading) }.layoutPriority(-1)
                        .frame(maxHeight: height == nil ? nil : .infinity, alignment: .top)
                }
                if hasFoot { DialogFoot(padding: footPadding) { foot } }
            }
            .padding(1) // the border
        }
    }
}

struct DialogFoot<Content: View>: View {
    var padding = EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(padding)
            .background(pal.bg.color)
            .padding(.top, 1)
            .lineAbove(pal.border)
    }
}

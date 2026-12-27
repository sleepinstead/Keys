import AppKit
import Carbon.HIToolbox
import SwiftUI

// --------------------------------------------------------------- text field

/// What a recovery-code block does with keys the plain field would swallow.
struct FieldKeys { var erase: () -> Void; var paste: (String) -> Void }
private struct FieldKeysKey: EnvironmentKey { static let defaultValue: FieldKeys? = nil }
extension EnvironmentValues { var fieldKeys: FieldKeys? { get { self[FieldKeysKey.self] } set { self[FieldKeysKey.self] = newValue } } }

/// The AppKit field inside `Input`: plain or secure, swapped in place when the value is revealed.
struct RawField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var font: NSFont, placeholderFont: NSFont
    var color: NSColor, faint: NSColor, selection: NSColor
    var secure = false, disabled = false
    /// Centred text with this much space after each letter (the browser code).
    var kern: CGFloat?
    var label = ""
    var box: AnchorBox
    var line: (height: CGFloat, baseline: CGFloat)
    var onSubmit: (() -> Void)?
    var onFocus: (Bool) -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.fieldKeys) private var special

    final class Plain: NSTextField { var host: Holder?; override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { host?.began() }; return ok }
        /// A field keeps only one line of a paste; the code blocks want them all.
        func textView(_ v: NSTextView, shouldChangeTextIn r: NSRange, replacementString s: String?) -> Bool {
            guard let paste = host?.spec.special?.paste, let s, !s.isEmpty, let full = Clipboard.board.string(forType: .string), full.contains(where: \.isNewline) else { return true }
            let bare = { (t: String) in t.filter { !$0.isWhitespace } }
            guard bare(full).hasPrefix(bare(s)), s.count > 1 else { return true }
            DispatchQueue.main.async { paste(full) }
            return false
        }
    }
    final class Secret: NSSecureTextField { var host: Holder?; override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { host?.began() }; return ok } }

    final class Holder: NSView, NSTextFieldDelegate {
        var field: NSTextField!
        var spec: RawField!
        override var isFlipped: Bool { true }
        func make(secure: Bool) {
            let old = field, focused = old.map { window?.firstResponder === $0.currentEditor() && $0.currentEditor() != nil } ?? false
            let f: NSTextField = secure ? Secret() : Plain()
            (f as? Plain)?.host = self
            (f as? Secret)?.host = self
            f.isBordered = false; f.drawsBackground = false; f.focusRingType = .none
            // usesSingleLineMode would pin the baseline to 13 pt whatever the font.
            f.usesSingleLineMode = false; f.maximumNumberOfLines = 1
            f.lineBreakMode = .byClipping; f.cell?.wraps = false; f.cell?.isScrollable = true
            f.delegate = self
            f.isAutomaticTextCompletionEnabled = false
            f.contentType = nil
            field = f
            old?.removeFromSuperview()
            addSubview(f)
            if focused { window?.makeFirstResponder(f); f.currentEditor()?.selectedRange = NSRange(location: (f.stringValue as NSString).length, length: 0) }
        }
        func began() {
            spec.onFocus(true)
            if let e = field.currentEditor() as? NSTextView {
                e.insertionPointColor = spec.color
                e.selectedTextAttributes = [.backgroundColor: spec.selection]
                e.isAutomaticQuoteSubstitutionEnabled = false; e.isAutomaticDashSubstitutionEnabled = false; e.isAutomaticTextReplacementEnabled = false
                e.isAutomaticSpellingCorrectionEnabled = false; e.isContinuousSpellCheckingEnabled = false; e.isGrammarCheckingEnabled = false
            }
            MainActor.assumeIsolated { FocusCenter.shared.fieldFocused(spec.box.view) }
        }
        func controlTextDidChange(_ n: Notification) {
            spec.text = field.stringValue
            // A binding may shorten what was typed. Look once the view has updated: until then it can still give the old text.
            DispatchQueue.main.async { [self] in show(spec.text) }
        }
        /// Replaces the text, leaving the caret at the end instead of selecting everything.
        func show(_ text: String) {
            guard field.stringValue != text else { return }
            field.stringValue = text
            field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        func controlTextDidEndEditing(_ n: Notification) {  spec.onFocus(false) }
        func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
            // Taken even when nothing is submitted: the field would select its whole text.
            if s == #selector(NSResponder.insertNewline(_:)) { spec.onSubmit?(); return true }
            if s == #selector(NSResponder.deleteBackward(_:)), field.stringValue.isEmpty, let k = spec.special { k.erase(); return true }
            // Escape belongs to the dialog; here it would clear a completion list.
            return s == #selector(NSResponder.cancelOperation(_:))
        }
        override func layout() {
            super.layout()
            // The baseline sits where the web input's line box puts it.
            let h = field.intrinsicContentSize.height
            let top = (bounds.height - spec.line.height) / 2 + spec.line.baseline - field.firstBaselineOffsetFromTop
            field.frame = NSRect(x: -2, y: top, width: bounds.width + 4, height: h)
        }
    }

    func makeNSView(context: Context) -> Holder { let h = Holder(); h.spec = self; h.make(secure: secure); update(h); return h }
    func updateNSView(_ h: Holder, context: Context) {
        h.spec = self
        if (h.field is NSSecureTextField) != secure { h.make(secure: secure) }
        update(h)
    }
    private func update(_ h: Holder) {
        let f = h.field!
        h.show(text)
        if f.font != font { f.font = font; h.needsLayout = true }
        if let kern {
            f.alignment = .center
            f.allowsEditingTextAttributes = true
            let p = NSMutableParagraphStyle(); p.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern, .paragraphStyle: p]
            if let e = f.currentEditor() as? NSTextView {
                e.textStorage?.setAttributes(attrs, range: NSRange(location: 0, length: e.textStorage?.length ?? 0))
                e.typingAttributes = attrs
            } else { f.attributedStringValue = NSAttributedString(string: text, attributes: attrs) }
        }
        f.textColor = color
        f.isEnabled = !disabled
        f.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: kern.map { _ in
            let p = NSMutableParagraphStyle(); p.alignment = .center
            return [.font: placeholderFont, .foregroundColor: faint, .kern: placeholderFont.pointSize * 0.2, .paragraphStyle: p]
        } ?? {
            // A long one is cut off at the edge, not wrapped out of sight.
            let p = NSMutableParagraphStyle(); p.lineBreakMode = .byClipping
            return [.font: placeholderFont, .foregroundColor: faint, .paragraphStyle: p]
        }())
        f.setAccessibilityLabel(label)
        box.field = { [weak h] in h?.field }
        (f.currentEditor() as? NSTextView)?.insertionPointColor = color
    }
}

/// `.input`: border, hover and focus colours, leading icon, trailing control.
struct Input: View {
    enum Size { case sm, md, lg }
    var label: String
    @Binding var text: String
    var placeholder = ""
    var size: Size = .md
    var secure = false, mono = false, invalid = false, success = false, disabled = false, auto = false, bare = false
    var lead: Glyph?, trail: AnyView?
    var key: String?
    var height: CGFloat?, font: CGFloat?, weight: CGFloat = 400, radius: CGFloat?, padLeft: CGFloat?, padRight: CGFloat?
    var zoom: CGFloat = 1
    var kern: CGFloat?
    var onFocus: ((Bool) -> Void)?
    var onSubmit: (() -> Void)?
    @State private var focus = FocusState2()
    @State private var focused = false
    @State private var hover = false
    @State private var box = AnchorBox()
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow

    init(_ label: String, text: Binding<String>, placeholder: String = "", size: Size = .md, secure: Bool = false, mono: Bool = false, invalid: Bool = false,
         success: Bool = false, disabled: Bool = false, auto: Bool = false, bare: Bool = false, lead: Glyph? = nil, trail: AnyView? = nil, key: String? = nil,
         height: CGFloat? = nil, font: CGFloat? = nil, weight: CGFloat = 400, radius: CGFloat? = nil, padLeft: CGFloat? = nil, padRight: CGFloat? = nil, zoom: CGFloat = 1, kern: CGFloat? = nil,
         onFocus: ((Bool) -> Void)? = nil, onSubmit: (() -> Void)? = nil) {
        (self.label, _text, self.placeholder, self.size, self.secure, self.mono) = (label, text, placeholder, size, secure, mono)
        (self.invalid, self.success, self.disabled, self.auto, self.bare, self.lead, self.trail, self.key) = (invalid, success, disabled, auto, bare, lead, trail, key)
        self.zoom = zoom
        self.kern = kern
        (self.height, self.font, self.weight, self.radius, self.padLeft, self.padRight, self.onFocus, self.onSubmit) = (height, font, weight, radius, padLeft, padRight, onFocus, onSubmit)
    }

    var body: some View {
        let h = height ?? (size == .sm ? 32 : size == .lg ? 44 : 38) * zoom
        let r = radius ?? (size == .sm ? 8 : size == .lg ? 12 : 10) * zoom
        let plain = font ?? (size == .sm ? 13 : size == .lg ? 15 : 14) * zoom
        // Narrow windows use 16 px inputs, as the web layout does.
        let big = narrow && (font == nil || kern != nil)
        let base = big ? 16 : kern != nil ? 14 : plain
        let own = kern != nil && text.isEmpty ? base : mono ? (big ? 16 : font ?? 13.5 * zoom) : base
        let line: CGFloat = success ? 3 : 0
        let border = success ? pal.good : invalid ? pal.danger : focused ? pal.text3 : hover ? pal.borderStrong : pal.border
        RawField(text: $text, placeholder: placeholder, font: Type.ns(own, weight, mono: mono), placeholderFont: Type.ns(base, weight),
                 color: pal.text.ns, faint: pal.text4.ns, selection: pal.text.alpha(0.16).ns, secure: secure, disabled: disabled, kern: kern, label: label, box: box,
                 line: Type.line(own, 1.45, mono: mono), onSubmit: onSubmit) { on in
            DispatchQueue.main.async { focused = on; onFocus?(on) }
        }
        .padding(.leading, padLeft ?? (lead != nil ? 42 * zoom : size == .sm ? 10 : 12) + (bare ? -12 : 0))
        .padding(.trailing, padRight ?? (trail != nil ? 44 * zoom : size == .sm ? 10 : 12) + (bare ? -12 : 0))
        .frame(maxWidth: .infinity).frame(height: h)
        .background(Focusable(state: focus, label: label, key: key, enabled: !disabled, auto: auto, box: box))
        // Being off while a password is checked drops the caret: give it back, so the next try can be typed.
        .onChange(of: disabled) { _, off in if !off, focus.on { DispatchQueue.main.async { FocusCenter.shared.focus(box.view) } } }
        .box(bare ? .clear : size == .lg && !focused ? pal.subtle : pal.bg, border: bare ? .clear : border, radius: r)
        .overlay {
            if line > 0 { RoundedRectangle(cornerRadius: r + 3, style: .circular).inset(by: -3).strokeBorder(pal.good.alpha(0.18).color, lineWidth: 3) }
        }
        .overlay(alignment: .leading) {
            if let lead { Icon(lead.name, lead.size, stroke: lead.stroke * zoom).foregroundStyle(pal.text3.color).padding(.leading, 14 * zoom).allowsHitTesting(false) }
        }
        .overlay(alignment: .trailing) { trail.map { $0.padding(.trailing, 7 * zoom) } }
        .opacity(disabled ? 0.6 : 1)
        .hover($hover)
        .animation(Motion.quick, value: focused)
        .animation(Motion.quick, value: hover)
        .animation(Motion.quick, value: invalid)
    }
}

/// `.field`: label, control, hint.
struct Field<Content: View>: View {
    var label: String
    var hint: String?, bad = false
    var gap: CGFloat = 7, size: CGFloat = 13, weight: CGFloat = 550, muted = false, center = false
    /// A 72-high field: the spare height goes to its rows, as a stretched grid does.
    var tall = false
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    init(_ label: String, hint: String? = nil, bad: Bool = false, gap: CGFloat = 7, size: CGFloat = 13, weight: CGFloat = 550, muted: Bool = false, center: Bool = false, tall: Bool = false, @ViewBuilder content: () -> Content) {
        self.tall = tall
        (self.label, self.hint, self.bad, self.gap, self.size, self.weight, self.muted, self.center, self.content) = (label, hint, bad, gap, size, weight, muted, center, content())
    }
    var body: some View {
        VStack(alignment: center ? .center : .leading, spacing: gap + (tall && hint == nil ? 4.5 : 0)) {
            Txt(label, size, weight, muted ? pal.text2 : pal.text).accessibilityHidden(true)
            content
            if let hint { Txt(hint, 12.5, 400, bad ? pal.dangerText : pal.text3, align: center ? .center : .leading) }
        }
        .frame(minHeight: tall ? 72 : 0, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `<textarea class="input">`
struct TextArea: View {
    var label: String
    @Binding var text: String
    var placeholder = ""
    var mono = false
    var minHeight: CGFloat = 96, maxHeight: CGFloat = 360
    var key: String?
    @State private var focus = FocusState2()
    @State private var focused = false
    @State private var hover = false
    @State private var height: CGFloat = 0
    /// Dragged taller or shorter by its corner (`resize: vertical`).
    @State private var dragged: CGFloat?
    @State private var from: CGFloat?
    @State private var box = AnchorBox()
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    init(_ label: String, text: Binding<String>, placeholder: String = "", mono: Bool = false, minHeight: CGFloat = 96, maxHeight: CGFloat = 360, key: String? = nil) {
        (self.label, _text, self.placeholder, self.mono, self.minHeight, self.maxHeight, self.key) = (label, text, placeholder, mono, minHeight, maxHeight, key)
    }
    var body: some View {
        let size: CGFloat = narrow ? 16 : mono ? 13.5 : 14
        RawArea(text: $text, placeholder: placeholder, font: Type.ns(size, mono: mono), line: Type.line(size, 1.55, mono: mono), color: pal.text.ns, faint: pal.text4.ns,
                selection: pal.text.alpha(0.16).ns, label: label, box: box, height: $height) { on in DispatchQueue.main.async { focused = on } }
            .frame(height: shown)
            .background(Focusable(state: focus, label: label, key: key, box: box))
            .box(pal.bg, border: focused ? pal.text3 : hover ? pal.borderStrong : pal.border, radius: 10)
            .overlay(alignment: .bottomTrailing) {
                Path { p in for d: CGFloat in [7.5, 4] { p.move(to: CGPoint(x: 11 - d, y: 11)); p.addLine(to: CGPoint(x: 11, y: 11 - d)) } }
                    .stroke(pal.text3.color, lineWidth: 0.75).frame(width: 13, height: 13)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in if from == nil { from = shown }; dragged = max(80, (from ?? 0) + g.translation.height) }
                        .onEnded { _ in from = nil })
                    .accessibilityHidden(true)
            }
            .hover($hover)
            .animation(Motion.quick, value: focused)
            .animation(Motion.quick, value: hover)
    }
    private var shown: CGFloat { dragged ?? min(maxHeight, max(minHeight, height)) }
}

private struct RawArea: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var font: NSFont
    var line: (height: CGFloat, baseline: CGFloat)
    var color: NSColor, faint: NSColor, selection: NSColor
    var label: String
    var box: AnchorBox
    @Binding var height: CGFloat
    var onFocus: (Bool) -> Void

    final class Area: NSTextView {
        var placeholder = NSAttributedString()
        var spec: RawArea?
        // The click that brings Keys to the front also puts the cursor here, as in every other field.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { spec?.onFocus(true); if let b = spec?.box { MainActor.assumeIsolated { FocusCenter.shared.fieldFocused(b.view) } } }
            return ok
        }
        override func resignFirstResponder() -> Bool { let ok = super.resignFirstResponder(); if ok { spec?.onFocus(false) }; return ok }
        override func draw(_ dirty: NSRect) {
            super.draw(dirty)
            if string.isEmpty { placeholder.draw(in: NSRect(x: textContainerInset.width, y: textContainerInset.height, width: bounds.width - 2 * textContainerInset.width, height: bounds.height)) }
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var spec: RawArea
        var look: NSDictionary?
        /// What the view holds, as a Swift string: AppKit's own is so slow to compare that long notes lag.
        var shown = ""
        init(_ s: RawArea) { spec = s }
        func textDidChange(_ n: Notification) {
            guard let v = n.object as? Area else { return }
            shown = v.string
            shown.makeContiguousUTF8()
            spec.text = shown
            measure(v)
        }
        func measure(_ v: Area) {
            guard let c = v.textContainer, let l = v.layoutManager else { return }
            l.ensureLayout(for: c)
            let h = max(l.usedRect(for: c).height, spec.line.height) + 2 * v.textContainerInset.height
            if abs(h - spec.height) > 0.5 { DispatchQueue.main.async { self.spec.height = h } }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        let v = Area(usingTextLayoutManager: false)
        v.isRichText = false; v.drawsBackground = false; v.allowsUndo = true
        v.isAutomaticQuoteSubstitutionEnabled = false; v.isAutomaticDashSubstitutionEnabled = false; v.isAutomaticTextReplacementEnabled = false
        v.isAutomaticSpellingCorrectionEnabled = false; v.isContinuousSpellCheckingEnabled = false
        v.textContainerInset = NSSize(width: 12, height: 9)
        v.textContainer?.lineFragmentPadding = 0
        v.textContainer?.widthTracksTextView = true
        v.isVerticallyResizable = true; v.autoresizingMask = [.width]
        v.delegate = context.coordinator
        scroll.documentView = v
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let v = scroll.documentView as? Area else { return }
        context.coordinator.spec = self
        v.spec = self
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = line.height; p.maximumLineHeight = line.height
        let natural = font.ascender - font.descender
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p, .baselineOffset: (line.height - natural) / 2]
        v.typingAttributes = attrs
        v.defaultParagraphStyle = p
        // Typed text already has the look; styling a long note again on every key makes typing lag.
        let look = NSDictionary(dictionary: attrs), restyle = context.coordinator.look != look
        context.coordinator.look = look
        if context.coordinator.shown != text { context.coordinator.shown = text; v.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs)) }
        else if restyle { v.textStorage?.setAttributes(attrs, range: NSRange(location: 0, length: (text as NSString).length)) }
        v.insertionPointColor = color
        v.selectedTextAttributes = [.backgroundColor: selection]
        var faded = attrs; faded[.foregroundColor] = faint
        v.placeholder = NSAttributedString(string: placeholder, attributes: faded)
        v.setAccessibilityLabel(label)
        v.needsDisplay = true
        box.field = { [weak v] in v }
        DispatchQueue.main.async { context.coordinator.measure(v) }
    }
}

// ---------------------------------------------------------------- strength

struct Strength: Decodable, Equatable { var score: Int; var crackTime: String }
enum StrengthWords {
    static let words = ["Very weak", "Weak", "Fair", "Strong", "Very strong"]
    enum Tone { case bad, warn, good }
    static func tone(_ score: Int) -> Tone { score < 2 ? .bad : score == 2 ? .warn : .good }
    static func color(_ t: Tone) -> RGBA { t == .bad ? Badge.bad : t == .warn ? Badge.warn : Badge.good }
}

/// Rates a password 140 ms after the last change; nil while the shown rating is out of date.
@MainActor @Observable final class StrengthRater {
    private(set) var result: Strength?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var last: (String, [String])?
    func rate(_ password: String, _ inputs: [String] = [], delay: Double = 0.14) {
        if let last, last.0 == password, last.1 == inputs { return }
        last = (password, inputs)
        task?.cancel()
        result = nil
        guard !password.isEmpty else { return }
        task = Task {
            try? await Task.sleep(for: .seconds(delay))
            if Task.isCancelled { return }
            let r: Strength? = try? await Core.send("POST", "/tools/strength", ["password": password, "userInputs": inputs])
            if !Task.isCancelled { result = r }
        }
    }
}

struct StrengthMeter: View {
    var result: Strength?
    @Environment(\.pal) private var pal
    var body: some View {
        let score = result?.score ?? -1
        let tone = StrengthWords.tone(score)
        let filled = score < 0 ? 0 : max(1, score)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(1 ... 4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2, style: .circular)
                        .fill((i <= filled ? (tone == .bad ? pal.danger : tone == .warn ? RGBA(0xd97706) : pal.good) : pal.active).color)
                        .frame(height: 4)
                }
            }
            .animation(Motion.ease(0.25), value: filled)
            HStack(spacing: 8) {
                if let result {
                    Txt(StrengthWords.words[result.score], 12.5, 600, tone == .bad ? pal.dangerText : tone == .warn ? pal.warnText : pal.goodText)
                    Txt("Takes \(result.crackTime) to crack", 12.5, 400, pal.text3)
                } else {
                    Txt(" ", 12.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Password strength")
        .accessibilityValue(score >= 0 ? StrengthWords.words[score] : "Not rated")
    }
}

// -------------------------------------------------------------- digit boxes

/// One box per digit. Masked boxes keep other apps from reading the keys, as password fields do.
struct DigitField: View {
    var label: String
    var length: Int
    @Binding var value: String
    var masked = true, invalid = false, success = false, disabled = false, auto = false, small = false, center = true
    var zoom: CGFloat = 1
    var key: String?
    var onComplete: ((String) -> Void)?
    /// Return in the field, as in any form.
    var onSubmit: (() -> Void)?
    @State private var focus = FocusState2()
    @State private var shake = 0
    @State private var secured = false
    @State private var front = NSApp.isActive
    @State private var arrived = false
    @State private var blink = Date()
    @State private var box = AnchorBox()
    @Environment(\.pal) private var pal

    init(_ label: String, length: Int, value: Binding<String>, masked: Bool = true, invalid: Bool = false, success: Bool = false, disabled: Bool = false,
         auto: Bool = false, small: Bool = false, center: Bool = true, zoom: CGFloat = 1, key: String? = nil, onSubmit: (() -> Void)? = nil, onComplete: ((String) -> Void)? = nil) {
        self.onSubmit = onSubmit
        (self.label, self.length, _value, self.masked, self.invalid, self.success) = (label, length, value, masked, invalid, success)
        (self.disabled, self.auto, self.small, self.center, self.zoom, self.key, self.onComplete) = (disabled, auto, small, center, zoom, key, onComplete)
    }

    private func set(_ next: String) {
        let v = String(next.filter { $0.isASCII && $0.isNumber }.prefix(length))
        guard v != value else { return }
        value = v
        blink = Date()
        if v.count == length { onComplete?(v) }
    }

    var body: some View {
        let cell: CGFloat = (small ? 46 : 54) * zoom, gap: CGFloat = (small ? 6 : 7) * zoom
        GeometryReader { geo in
            let side = min(cell, (geo.size.width - 5 * gap - 20 * zoom) / 6)
            HStack(spacing: gap) {
                ForEach(0 ..< length, id: \.self) { i in
                    if length == 6, i == 3 { Circle().fill(pal.borderStrong.color).frame(width: 4 * zoom, height: 4 * zoom).padding(.horizontal, 8 * zoom - gap / 2) }
                    box(i, side: side)
                }
            }
            .frame(width: geo.size.width, height: cell, alignment: center ? .center : .leading)
        }
        .frame(height: cell)
        .modifier(Shake(n: CGFloat(shake)))
        .contentShape(Rectangle())
        .background(Focusable(state: focus, label: label, key: key, enabled: !disabled, auto: auto, clickable: true, box: box))
        .onChange(of: focus.on) { _, on in if on { blink = Date() } }
        .onKeys { k in
            guard focus.on, !disabled else { return false }
            if k.cmd, k.key == "v" { set(value + (Clipboard.board.string(forType: .string) ?? "")); return true }
            if k.cmd, k.key == "Backspace" { set(""); return true }
            guard k.plain else { return false }
            if k.key == "Enter", let onSubmit { onSubmit(); return true }
            if k.key == "Backspace" { set(String(value.dropLast())); return true }
            if k.key.count == 1, let c = k.key.first, c.isASCII, c.isNumber { set(value + k.key); return true }
            return false
        }
        .opacity(disabled && !success ? 0.5 : 1)
        .onAppear { arrived = true }
        .onChange(of: invalid) { _, bad in
            guard bad else { return }
            if !Motion.reduced { withAnimation(.timingCurve(0.36, 0.07, 0.19, 0.97, duration: 0.42)) { shake += 1 } }
        }
        // A wrong PIN is checked with the field disabled, which drops the focus: take it back.
        .onChange(of: disabled) { _, off in if !off, invalid || auto { DispatchQueue.main.async { FocusCenter.shared.focus(box.view) } } }
        // Only while Keys is in front: left on, it would stop other apps' shortcuts and text expanders.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in front = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in front = false }
        .onChange(of: focus.on && masked && front) { _, on in
            if on != secured { secured = on; if on { EnableSecureEventInput() } else { DisableSecureEventInput() } }
        }
        .onDisappear { if secured { secured = false; DisableSecureEventInput() } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(value.count) of \(length) digits")
    }

    private func box(_ i: Int, side: CGFloat) -> some View {
        let chars = Array(value), ch = i < chars.count ? chars[i] : nil
        let current = focus.on && i == min(chars.count, length - 1) && (ch == nil || chars.count == length)
        let line = success ? pal.good : invalid ? pal.danger : current ? pal.text : ch != nil ? pal.borderStrong : pal.border
        let fill = success ? pal.good.srgb(0.07, pal.bg) : invalid ? pal.danger.srgb(0.05, pal.bg) : current || ch != nil ? pal.bg : pal.subtle
        let glow = success ? pal.good.alpha(0.10) : invalid ? pal.danger.alpha(0.12) : current ? pal.text.alpha(0.09) : .clear
        let r: CGFloat = (small ? 11 : 14) * zoom
        return ZStack {
            if let ch {
                Group {
                    if masked { Circle().fill((success ? pal.good : pal.text).color).frame(width: 10 * zoom, height: 10 * zoom) }
                    else { Txt(String(ch), (small ? 18 : 22) * zoom, 550, success ? pal.goodText : pal.text, tabular: true) }
                }
                .id(masked ? "dot" : String(ch))
                .transition(.asymmetric(insertion: .modifier(active: DigitIn(scale: 0.2, y: masked ? 0 : 6, opacity: 0), identity: DigitIn()),
                                        removal: .modifier(active: DigitIn(scale: 0.4, opacity: 0), identity: DigitIn()).animation(Motion.ease(0.1))))
            } else if current {
                TimelineView(.periodic(from: blink, by: 0.55)) { t in
                    let on = Int((t.date.timeIntervalSince(blink) / 0.55).rounded(.down)) % 2 == 0
                    RoundedRectangle(cornerRadius: 1).fill(pal.text.color).frame(width: 1.5, height: side * 0.4).opacity(on || Motion.reduced ? 1 : 0)
                        .animation(.easeInOut(duration: 0.1), value: on)
                }
            }
        }
        .animation(Motion.reduced ? nil : .interpolatingSpring(mass: 0.6, stiffness: 700, damping: 28), value: ch)
        .frame(width: side, height: side)
        .box(fill, border: line, radius: r)
        .overlay { RoundedRectangle(cornerRadius: r + 3, style: .circular).inset(by: -3).strokeBorder(glow.color, lineWidth: 3) }
        .offset(y: current && !invalid && !success ? -2 : 0)
        .animation(Motion.ease(0.18), value: line)
        .animation(Motion.smooth, value: current)
        // Boxes come in one after another.
        .opacity(arrived ? 1 : 0).scaleEffect(arrived ? 1 : 0.96).offset(y: arrived ? 0 : 6)
        .animation(Motion.ease(0.4)?.delay(Double(i) * 0.028), value: arrived)
    }
}

private struct DigitIn: ViewModifier {
    var scale: CGFloat = 1, y: CGFloat = 0, opacity = 1.0
    func body(content: Content) -> some View { content.scaleEffect(scale).offset(y: y).opacity(opacity) }
}

/// The keyframes of `otp-shake` and the lock card: −2, 5, −7, 7, 5, −2 px.
struct Shake: GeometryEffect {
    var n: CGFloat
    var stops: [(CGFloat, CGFloat)] = [(0, 0), (0.15, -2), (0.30, 5), (0.45, -7), (0.60, 7), (0.70, 5), (0.85, -2), (1, 0)]
    var animatableData: CGFloat { get { n } set { n = newValue } }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let t = n - n.rounded(.down)
        guard let i = stops.firstIndex(where: { $0.0 >= t }), i > 0 else { return ProjectionTransform() }
        let (a, b) = (stops[i - 1], stops[i])
        return ProjectionTransform(CGAffineTransform(translationX: a.1 + (b.1 - a.1) * (t - a.0) / (b.0 - a.0), y: 0))
    }
}

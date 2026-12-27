import SwiftUI

struct Generator: View {
    var compact = false
    var onUse: ((String) -> Void)?
    var onCopied: ((String, String) -> Void)?
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var opts = GeneratorOptions()
    @State private var ready = false
    @State private var value = ""
    @State private var copied = false
    @State private var timer: Task<Void, Never>?
    @State private var saving: Task<Void, Never>?
    @State private var strength = StrengthRater()
    @Environment(\.pal) private var pal
    @Environment(\.windowSize) private var win

    private static let sets: [(WritableKeyPath<GeneratorOptions, Bool>, String, String)] = [(\.lowercase, "Lowercase", "abc"), (\.uppercase, "Uppercase", "ABC"), (\.digits, "Digits", "123"), (\.symbols, "Symbols", "#$&")]
    private static let separators: [(String, String, String)] = [("-", "-", "Hyphen"), (".", ".", "Period"), ("_", "_", "Underscore"), (" ", "␣", "Space"), (",", ",", "Comma"), ("", "None", "None")]
    private var what: String { opts.mode == "pin" ? "PIN" : opts.mode == "passphrase" ? "passphrase" : "password" }

    private func regenerate() { value = (try? opts.generate()) ?? ""; strength.rate(value, delay: 0.08) }
    private func set<T>(_ k: WritableKeyPath<GeneratorOptions, T>, _ v: T) {
        var next = opts
        next[keyPath: k] = v
        if next.lowercase || next.uppercase || next.digits || next.symbols { opts = next }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Segmented("What to generate", [("random", "Password"), ("passphrase", "Passphrase"), ("pin", "PIN")], value: opts.mode, block: true) { set(\.mode, $0) }
            display
            if opts.mode == "pin" {
                Txt("PINs are short by design, so they rely on the service locking you out after a few wrong tries. Use one only where digits are required, like a phone, card or door code. Obvious ones like 1234, 0000 and 1212 are never generated.", 12.5, 400, pal.text3, lh: 1.55)
            } else { StrengthMeter(result: strength.result) }
            Swap(opts.mode, alignment: .topLeading) { controls }
            if !compact {
                Txt(opts.mode == "passphrase"
                    ? "Words come from the EFF’s 7,776-word list, picked with macOS’s secure random generator on this device. Nothing is sent anywhere."
                    : "Made on this device with macOS’s secure random generator. Nothing is sent anywhere.", 12.5, 400, pal.text4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if !ready { opts = vault.settings.generator; ready = true; regenerate() } }
        .onChange(of: opts) { _, now in
            regenerate()
            // Options, never generated values, are saved with the vault settings.
            saving?.cancel()
            guard now != vault.settings.generator else { return }
            saving = Task { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { save(now) } }
        }
        .onDisappear {
            saving?.cancel(); timer?.cancel()
            if ready, opts != vault.settings.generator { save(opts) } // changed just before closing
        }
    }

    private func save(_ o: GeneratorOptions) { Task { try? await vault.updateSettings(["generator": o.json]) } }

    private var display: some View {
        let size: CGFloat = (compact ? 16 : min(22, max(18, win.width * 0.024))) * (opts.mode == "pin" ? 1.25 : 1)
        let base = compact ? size : min(22, max(18, win.width * 0.024))
        return VStack(alignment: .leading, spacing: 12) {
            Txt(secretText(broken, base: pal.text, pal), size, 400, pal.text, lh: 1.35, ls: opts.mode == "pin" ? 0.18 : 0.01, mono: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: base * (compact ? 1.4 : 2.7), alignment: .topLeading)
                .accessibilityLabel(value)
            HStack(spacing: 6) {
                Txt("\(Int(opts.entropy)) bits", 12, 500, pal.text4, tabular: true)
                Spacer(minLength: 0)
                IconBtn("New \(what)", Glyph("RefreshCw"), outline: true) { regenerate() }
                if let onUse {
                    Btn("Use this \(what)", .primary, .sm, disabled: value.isEmpty) { onUse(value) }
                } else {
                    Press(label: copied ? "Copied" : "Copy", disabled: value.isEmpty, scale: 0.97, action: copy) { s in
                        HStack(spacing: 6) {
                            ZStack { if copied { Icon("Check", 15, stroke: 2.6).transition(Pop.icon) } else { Icon("Copy", 15).transition(.identity) } }.frame(width: 15, height: 15)
                            ZStack { if copied { Txt("Copied", 13, 550, pal.onPrimary, lines: 1).transition(Pop.word) } else { Txt("Copy", 13, 550, pal.onPrimary, lines: 1).transition(.identity) } }
                        }
                        .animation(Motion.quick, value: copied)
                        .foregroundStyle(pal.onPrimary.color).padding(.horizontal, 12).frame(minWidth: 88).frame(height: 32)
                        .box(s.hover ? pal.primaryHover : pal.primary, radius: 8)
                        .animation(Motion.quick, value: s.hover)
                    }
                    .fixedSize()
                    .opacity(value.isEmpty ? 0.45 : 1)
                }
            }
        }
        .padding(compact ? EdgeInsets(top: 13, leading: 13, bottom: 11, trailing: 13) : EdgeInsets(top: 19, leading: 19, bottom: 13, trailing: 19))
        .box(compact ? pal.bg : pal.subtle, border: pal.border, radius: 12)
    }
    /// Lines break between a passphrase's words, never inside one; anything else may break anywhere.
    private var broken: String {
        if opts.mode == "passphrase", !opts.separator.isEmpty { return value.map { opts.separator.contains($0) ? "\($0)\u{200B}" : "\($0)\u{2060}" }.joined().replacingOccurrences(of: " ", with: "\u{00A0}") }
        return opts.mode == "random" ? value.map(String.init).joined(separator: "\u{200B}") : value
    }
    private func copy() {
        Task {
            copied = await app.copy(value, what)
            if copied { onCopied?(value, what) }
            timer?.cancel()
            timer = Task { try? await Task.sleep(for: .seconds(1.6)); if !Task.isCancelled { copied = false } }
        }
    }

    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch opts.mode {
            case "random":
                SliderRow(label: "Length", value: min(64, opts.length), range: 8 ... 64) { set(\.length, $0) }
                AutoGrid(min: 0, gap: 8, fixed: win.width <= 420 ? 1 : 2) {
                    ForEach(Self.sets, id: \.1) { k, label, sample in chip(k, label, sample) }
                }
                SwitchRow(label: "Avoid look-alikes", desc: "Leaves out l, 1, I, O and 0", on: opts.excludeAmbiguous) { set(\.excludeAmbiguous, $0) }
            case "passphrase":
                SliderRow(label: "Words", value: opts.words, range: 3 ... 12) { set(\.words, $0) }
                VStack(alignment: .leading, spacing: 8) {
                    Txt("Between words", 14, 550)
                    HStack(spacing: 6) { ForEach(Array(Self.separators.enumerated()), id: \.offset) { i, s in separator(i, s) } }
                        .accessibilityElement(children: .contain).accessibilityLabel("Word separator")
                }
                SwitchRow(label: "Capitalise words", on: opts.capitalize) { set(\.capitalize, $0) }
                SwitchRow(label: "Add a number", desc: "Puts one digit after a random word", on: opts.includeNumber) { set(\.includeNumber, $0) }
            default:
                VStack(alignment: .leading, spacing: 8) {
                    Txt("Digits", 14, 550)
                    Segmented("PIN length", [4, 6, 8, 10, 12].map { ($0, "\($0) digits") }, value: opts.pinLength) { set(\.pinLength, $0) }
                        .frame(maxWidth: .infinity, alignment: .leading).background(pal.muted.color, in: RoundedRectangle(cornerRadius: 12, style: .circular))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ k: WritableKeyPath<GeneratorOptions, Bool>, _ label: String, _ sample: String) -> some View {
        let on = opts[keyPath: k], last = on && Self.sets.filter { opts[keyPath: $0.0] }.count == 1
        return Press(label: label, disabled: last, tip: last ? Tip(text: "At least one set is needed") : nil, radius: 10, selected: on, action: { set(k, !on) }) { s in
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 5, style: .circular).fill((on ? pal.primary : .clear).color)
                    .overlay { RoundedRectangle(cornerRadius: 5, style: .circular).strokeBorder((on ? pal.primary : pal.borderStrong).color, lineWidth: 1.5) }
                    .overlay { if on { Icon("Check", 12, stroke: 3, color: pal.onPrimary) } }
                    .frame(width: 16, height: 16)
                Txt(label, 13.5, 500).frame(maxWidth: .infinity, alignment: .leading)
                Txt(sample, 12, 400, pal.text4, mono: true).fixedSize()
            }
            .padding(.horizontal, 13).frame(height: 40)
            .box(s.fill(pal, pal.bg, pal.bg), border: on ? pal.text3 : s.hover ? pal.borderStrong : pal.border, radius: 10)
            .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: on)
        }
    }

    private func separator(_ i: Int, _ s: (String, String, String)) -> some View {
        let on = opts.separator == s.0, all = Self.separators
        return Press(label: s.2, key: "sep:\(i)", tabStop: on, selected: on, keys: { k in
            guard let step = ["ArrowRight": 1, "ArrowDown": 1, "ArrowLeft": -1, "ArrowUp": -1][k.key] else { return false }
            let n = (i + step + all.count) % all.count
            set(\.separator, all[n].0)
            focusControl("sep:\(n)", visible: true)
            return true
        }, action: { set(\.separator, s.0) }) { p in
            Txt(s.1, 14, 400, on ? pal.onPrimary : pal.text2, mono: true, lines: 1).fixedSize()
                .padding(.horizontal, 12).frame(minWidth: 40).frame(height: 34)
                .box(on ? pal.primary : p.fill(pal, pal.bg, pal.bg), border: on ? pal.primary : p.hover ? pal.borderStrong : pal.border, radius: 8)
                .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: on)
        }
        .fixedSize()
    }
}

struct SliderRow: View {
    var label: String, value: Int, range: ClosedRange<Int>
    var change: (Int) -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) { Txt(label, 14, 550); Spacer(); Txt("\(value)", 15, 600, tabular: true) }.frame(height: 21)
            Range_(label: label, value: value, range: range, change: change)
            HStack { Txt("\(range.lowerBound)", 11.5, 400, pal.text4); Spacer(); Txt("\(range.upperBound)", 11.5, 400, pal.text4) }.accessibilityHidden(true)
        }
    }
}

/// `<input type="range">` with the web UI's thin track.
struct Range_: View {
    var label: String, value: Int, range: ClosedRange<Int>
    var change: (Int) -> Void
    @State private var focus = FocusState2()
    @State private var box = AnchorBox()
    @Environment(\.pal) private var pal
    private func put(_ v: Int) { let n = min(range.upperBound, max(range.lowerBound, v)); if n != value { change(n) } }
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, span = CGFloat(range.count - 1), at = CGFloat(value - range.lowerBound) / span
            ZStack(alignment: .leading) {
                Rectangle().fill(pal.active.color).overlay(alignment: .leading) { Rectangle().fill(pal.text.color).frame(width: w * at) }.frame(height: 4).clipShape(RoundedRectangle(cornerRadius: 2, style: .circular))
                Circle().fill(.white).overlay { Circle().strokeBorder(pal.borderStrong.color, lineWidth: 1) }.frame(width: 18, height: 18).ring(focus.ring, radius: 9, pal).offset(x: (w - 18) * at)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in put(range.lowerBound + Int(((g.location.x - 9) / (w - 18) * span).rounded())) })
        }
        .frame(height: 20)
        .background(Focusable(state: focus, label: label, keys: { k in
            switch k.key {
            case "ArrowRight", "ArrowUp": put(value + 1)
            case "ArrowLeft", "ArrowDown": put(value - 1)
            case "Home": put(range.lowerBound)
            case "End": put(range.upperBound)
            case "PageUp": put(value + max(1, (range.count - 1) / 10))
            case "PageDown": put(value - max(1, (range.count - 1) / 10))
            default: return false
            }
            return true
        }, box: box))
        .accessibilityElement().accessibilityLabel(label).accessibilityValue("\(value)")
        .accessibilityAdjustableAction { put(value + ($0 == .increment ? 1 : -1)) }
    }
}

/// `.setting-row-flush` with a switch.
struct SwitchRow: View {
    var label: String
    var desc: String? = nil
    var on: Bool
    var change: (Bool) -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) { Txt(label, 14, 550); if let desc { Txt(desc, 12.5, 400, pal.text3) } }.frame(maxWidth: .infinity, alignment: .leading)
            Switch(label, on: on, change: change)
        }
    }
}

/// The generator, what was copied this session (memory only), and a short guide.
struct GeneratorPage: View {
    private struct Copied: Identifiable { var value: String, kind: String, id = UUID() }
    @State private var recent: [Copied] = []
    @State private var shown: UUID?
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal

    var body: some View {
        PageView(title: "Generator", lede: "Make a random password, a memorable passphrase, or a PIN, then copy it or save it to an item.") { EmptyView() } content: { w in
            if w + 95 > 860 {
                HStack(alignment: .top, spacing: 16) { card; side.frame(width: 320) }
            } else { VStack(spacing: 16) { card; side } }
        }
    }
    private var card: some View {
        Card { Generator(onCopied: { v, k in recent = Array(([Copied(value: v, kind: k)] + recent.filter { $0.value != v }).prefix(8)) }) }
    }
    private var side: some View {
        VStack(spacing: 14) {
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    SideTitle("Copied this session")
                    if recent.isEmpty {
                        Txt("Anything you copy shows up here until you leave this page. It’s never saved.", 13, 400, pal.text3, lh: 1.5)
                    } else {
                        VStack(spacing: 2) { ForEach(recent) { r in RecentRow(value: r.value, kind: r.kind, shown: shown == r.id) { shown = shown == r.id ? nil : r.id } } }.padding(.vertical, -4).padding(.horizontal, -6)
                    }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    SideTitle("Which kind to use")
                    Guide(items: [("Password", "Best for anything Keys fills in for you. 20 random characters is plenty."), ("Passphrase", "For things you type by hand, like a laptop login. Five words is strong."), ("PIN", "Only where digits are required: phones, cards, door codes.")])
                }
            }
        }
    }
}

private struct RecentRow: View {
    var value: String, kind: String, shown: Bool
    var toggle: () -> Void
    @State private var hover = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 8) {
            Press(label: shown ? "Hide value" : "Show value", radius: 4, action: toggle) { _ in
                Group { if shown { Txt(secretText(value, base: pal.text, pal), 13, 400, pal.text, ls: 0.01, mono: true, lines: 1) } else { MaskedText(size: 13, count: 10) } }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Txt(kind, 12, 400, pal.text4).fixedSize()
            CopyBtn("Copy \(kind)") { await app.copy(value, kind) }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .box(hover ? pal.subtle : .clear, radius: 8)
        .hover($hover)
    }
}

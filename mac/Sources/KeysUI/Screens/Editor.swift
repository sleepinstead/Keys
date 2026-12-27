import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Add or edit an item. Escape, the close button and the overlay all ask before discarding edits.
struct EditorDialog: View {
    var session: EditorSession
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var form: EntryInput
    private let initial: EntryInput
    @State private var showPassword: Bool
    @State private var generatorOpen = false
    @State private var saving = false
    @State private var error: String?
    @State private var preview: (origin: String, icon: String)?
    @State private var draft = DraftIcon()
    @State private var strength = StrengthRater()
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    @Environment(\.windowSize) private var win

    init(session: EditorSession) {
        self.session = session
        initial = session.entry?.input ?? EntryInput(type: session.type, categoryId: session.categoryId)
        _form = State(initialValue: initial)
        _showPassword = State(initialValue: session.entry == nil)
    }

    private var entry: Entry? { session.entry }
    private var hidden: Bool { vault.settings.hideIcons[form.type] }
    private var iconOrigin: String { form.type.hasSite && !hidden && form.icon.isEmpty ? SiteIcons.origin(form.url) : "" }
    private var previewIcon: String { preview.map { $0.origin == iconOrigin ? $0.icon : "" } ?? "" }
    private var titled: Bool { !form.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Dialog(entry == nil ? "New item" : "Edit item", description: entry.map(\.title) ?? "Everything you enter is encrypted before it’s saved.", width: 540, height: 660, bare: true, maxShare: 0.84, maxHeight: 660,
               footPadding: EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16), onEnter: submit, onClose: cancel) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) { fields }
                    .padding(EdgeInsets(top: 16, leading: 22, bottom: 22, trailing: 22))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: .infinity)
            .allowsHitTesting(!saving)
        } foot: {
            if !narrow { HStack(spacing: 6) { Kbd("⌘↵"); Txt("to save", 12.5, 400, pal.text4) }.padding(.leading, 6) }
            Spacer(minLength: 0)
            Btn("Cancel", disabled: saving, action: cancel)
            Btn(entry == nil ? "Save item" : "Save changes", .primary, loading: saving, disabled: !titled, action: submit)
        }
        .onAppear(perform: rate)
        .onChange(of: form) { _, _ in rate() }
        .task(id: iconOrigin) {
            let origin = iconOrigin
            guard !origin.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            let icon = await draft.load(origin)
            if !Task.isCancelled, !icon.isEmpty { preview = (origin, icon) }
        }
    }

    private func rate() { strength.rate(form.type == .login ? form.password : "", [form.username, form.title, hostname(form.url)]) }
    private func limited(_ k: WritableKeyPath<EntryInput, String>, _ n: Int? = nil) -> Binding<String> {
        Binding { form[keyPath: k] } set: { v in form[keyPath: k] = n.map { String(v.prefix($0)) } ?? v }
    }
    private func label<C: View>(_ s: String, hint: String? = nil, @ViewBuilder _ c: () -> C) -> some View { Field(s, hint: hint, gap: 6, size: 12.5, weight: 500, muted: true, content: c) }
    private func title(_ s: String) -> some View { Txt(s.uppercased(), 11, 600, pal.text4, lh: 1.2, ls: 0.07).accessibilityLabel(s).accessibilityAddTraits(.isHeader) }
    private func section<C: View>(_ s: String, first: Bool = false, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 14) { title(s); c() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, first ? 0 : 19)
            .overlay(alignment: .top) { if !first { pal.border.color.frame(height: 1) } }
    }

    // ---- fields

    @ViewBuilder private var fields: some View {
        let t = form.type
        if entry == nil { Segmented("Item type", EntryType.allCases.map { ($0, $0.one) }, value: t, block: true, tight: true) { form.type = $0 } }

        HStack(alignment: .bottom, spacing: 12) {
            if !hidden { IconPicker(icon: form.icon.isEmpty ? previewIcon : form.icon, title: form.title, type: t, url: form.url) { form.icon = $0 } }
            label("Name") {
                Input("Name", text: limited(\.title, 200), placeholder: t == .login ? "e.g. GitHub" : t == .apiKey ? "e.g. Stripe live key" : t == .note ? "e.g. Wi-Fi details" : t == .card ? "e.g. Everyday card" : t == .identity ? "e.g. Home address" : "e.g. Google account",
                      size: .lg, auto: true, font: 14.5, weight: 500, onSubmit: submit)
            }
            IconBtn(form.favorite ? "Remove from favorites" : "Add to favorites", Glyph("Star", 18), size: 40, tint: form.favorite ? pal.favorite : nil, fill: form.favorite ? pal.favorite : nil) { form.favorite.toggle() }
                .padding(.bottom, 2)
        }
        .padding(.bottom, 19).lineBelow(pal.border)

        section("Details", first: true) { details }
            .id(t)
            .modifier(FadeUp())

        if vault.settings.categoriesEnabled {
            section("Organise") {
                label("Category") {
                    Select("Category", [("", "None")] + vault.categories.map { ($0.id, $0.name) }, value: form.categoryId ?? "", block: true) { form.categoryId = $0.isEmpty ? nil : $0 }
                }
            }
        }
        if t != .note {
            section("Extra fields") {
                if !form.customFields.isEmpty { VStack(spacing: 8) { ForEach(Array(form.customFields.enumerated()), id: \.element.id) { i, f in custom(i, f) } } }
                Btn("Add field", .ghost, .sm, icon: Glyph("Plus", 14)) { form.customFields.append(CustomField(id: UUID().uuidString.lowercased(), label: "", value: "", hidden: false)) }
            }
        }
        if let error { FormError(error) }
    }

    @ViewBuilder private var details: some View {
        let t = form.type
        if !t.fields.isEmpty {
            AutoGrid(min: 0, gap: 12, fixed: win.width <= 860 ? 1 : 2) {
                ForEach(t.fields) { f in
                    label(f.label) {
                        Input(f.label, text: Binding { form.details[f.id] ?? "" } set: { form.details[f.id] = $0.isEmpty ? nil : String($0.prefix(300)) }, placeholder: f.placeholder, secure: f.secret && !showPassword, mono: f.mono,
                              trail: f.secret ? AnyView(IconBtn("\(showPassword ? "Hide" : "Show") \(f.what)", Glyph(showPassword ? "EyeOff" : "Eye")) { showPassword.toggle() }.padding(.trailing, -3)) : nil, onSubmit: submit)
                    }
                }
            }
        }
        if t.hasSite {
            AutoGrid(min: 0, gap: 12, fixed: win.width <= 860 ? 1 : 2) {
                label(t.usernameLabel) { Input(t.usernameLabel, text: limited(\.username, 512), placeholder: t == .apiKey ? "Optional" : "Email or username", onSubmit: submit) }
                label(t.urlLabel) { Input(t.urlLabel, text: limited(\.url), placeholder: "example.com", onSubmit: submit) }
            }
        }
        if t == .login, !form.url.isEmpty || !form.urls.isEmpty { moreSites }
        if t == .login || t == .apiKey {
            VStack(alignment: .leading, spacing: 6) {
                Txt(t.passwordLabel, 12.5, 500, pal.text2).accessibilityHidden(true)
                HStack(spacing: 8) {
                    Input(t.passwordLabel, text: limited(\.password, 4096), secure: !showPassword, mono: true,
                          trail: AnyView(IconBtn("\(showPassword ? "Hide" : "Show") \(t.passwordLabel.lowercased())", Glyph(showPassword ? "EyeOff" : "Eye")) { showPassword.toggle() }.padding(.trailing, -3)), onSubmit: submit)
                    Btn("Generate", generatorOpen ? .secondary : .outline, icon: Glyph("Sparkles", 15), height: 38, expanded: generatorOpen) { generatorOpen.toggle() }
                }
                if t == .login, !form.password.isEmpty, !generatorOpen { StrengthMeter(result: strength.result) }
                if let e = entry, !e.password.isEmpty, form.password != e.password, !generatorOpen { kept }
            }
            .padding(.bottom, -14)
            VStack(alignment: .leading, spacing: 0) {
                Reveal(generatorOpen) {
                    Generator(compact: true, onUse: { form.password = $0; showPassword = true; generatorOpen = false })
                        .padding(15).box(pal.subtle, border: pal.border, radius: 12).padding(.top, 14)
                }
                if let e = entry, !e.password.isEmpty, form.password != e.password, generatorOpen { kept.padding(.top, 6) }
            }
        }
        if t == .login {
            let bad = !form.totp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && Totp.code(form.totp) == nil
            Field("Two-factor key", hint: bad ? "Keys can’t read this. Paste the setup key or the otpauth:// link the site shows." : nil, bad: true, gap: 6, size: 12.5, weight: 500, muted: true) {
                Input("Two-factor key", text: limited(\.totp, 2048), placeholder: "Setup key from the site", secure: !showPassword, mono: true, onSubmit: submit)
            }
        }
        if t == .recovery {
            VStack(alignment: .leading, spacing: 6) {
                Txt("Recovery codes", 12.5, 500, pal.text2)
                CodeBlocks(value: form.codes) { form.codes = $0 }
            }
        }
        // Other kinds only show notes when they already have some (from an import, say), so those are never hidden or lost.
        if t == .note || entry?.notes.isEmpty == false {
            label(t.notesLabel) {
                TextArea(t.notesLabel, text: limited(\.notes), placeholder: "Write anything. It’s encrypted like everything else.", minHeight: t == .note ? 237 : 107, maxHeight: t == .note ? 237 : 107)
            }
        }
    }

    /// Other websites the same login works on.
    private var moreSites: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(form.urls.enumerated()), id: \.offset) { i, _ in
                HStack(spacing: 6) {
                    Input("Website \(i + 2)", text: Binding { form.urls.indices.contains(i) ? form.urls[i] : "" } set: { if form.urls.indices.contains(i) { form.urls[i] = $0 } }, placeholder: "another-site.com", key: "site:\(i)", onSubmit: submit)
                    IconBtn("Remove website \(i + 2)", Glyph("X")) { if form.urls.indices.contains(i) { form.urls.remove(at: i) } }
                }
            }
            if form.urls.count < maxWebsites {
                Btn("Add website", .ghost, .sm, icon: Glyph("Plus", 14)) {
                    form.urls.append("")
                    let n = form.urls.count - 1
                    DispatchQueue.main.async { focusControl("site:\(n)") }
                }
            }
        }
    }

    private var kept: some View { Txt("The old one is kept in this item’s password history.", 12.5, 400, pal.text3) }

    @ViewBuilder private func custom(_ i: Int, _ f: CustomField) -> some View {
        let bind: (WritableKeyPath<CustomField, String>) -> Binding<String> = { k in
            Binding { form.customFields.first { $0.id == f.id }?[keyPath: k] ?? "" } set: { v in if let n = form.customFields.firstIndex(where: { $0.id == f.id }) { form.customFields[n][keyPath: k] = v } }
        }
        let name = Input("Field \(i + 1) label", text: bind(\.label), placeholder: "Label", onSubmit: submit)
        let value = Input("Field \(i + 1) value", text: bind(\.value), placeholder: "Value", secure: f.hidden, mono: f.hidden, onSubmit: submit)
        let eye = IconBtn(f.hidden ? "Show value" : "Hide value", Glyph(f.hidden ? "EyeOff" : "Eye")) { if let n = form.customFields.firstIndex(where: { $0.id == f.id }) { form.customFields[n].hidden.toggle() } }
        let remove = IconBtn("Remove field", Glyph("X")) { form.customFields.removeAll { $0.id == f.id } }
        if narrow {
            VStack(spacing: 6) { HStack(spacing: 6) { name; eye; remove }; value.padding(.trailing, 76) }
        } else {
            HStack(spacing: 6) { SplitRow(left: 0.7, right: 1.3, gap: 6) { name; value }; eye; remove }
        }
    }

    // ---- actions

    private func cancel() {
        guard !saving else { return }
        if form == initial { vault.editor = nil; return }
        let n = session.id
        Task { if await app.confirm("Discard changes?", "Your edits to this item haven’t been saved.", "Discard", danger: true), vault.editor?.id == n { vault.editor = nil } }
    }

    private func submit() {
        guard titled, !saving else { return }
        error = nil
        saving = true
        Task {
            do {
                // Fields the chosen kind doesn't show are cleared, so switching kinds never saves hidden leftovers.
                // Only when the kind changed here: an existing item keeps any imported extras it already had.
                let t = form.type, drop = entry == nil || entry?.type != t
                var out = form
                let origin = iconOrigin
                if out.icon.isEmpty { out.icon = previewIcon }
                if out.icon.isEmpty, !origin.isEmpty { out.icon = await draft.soon(origin) }
                if drop {
                    if !t.hasSite { out.username = ""; out.url = "" }
                    if t != .login { out.totp = ""; out.urls = [] }
                    if t != .login, t != .apiKey { out.password = "" }
                    if t != .note, entry?.notes.isEmpty != false { out.notes = "" }
                }
                out.totp = out.totp.trimmingCharacters(in: .whitespacesAndNewlines)
                out.urls = out.urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if t.fields.isEmpty { out.details = [:] } else if let e = out.details["expiry"] { out.details["expiry"] = Core.call("expiry", e) as? String ?? e }
                let codes = form.codes.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
                out.codes = t == .recovery || !drop ? codes : ""
                out.customFields = drop && t == .note ? [] : form.customFields.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty || !$0.value.isEmpty }
                var body = out.json
                let saved: Entry
                if let e = entry { body["baseRevision"] = e.revision; saved = try await Core.send("PUT", "/entries/\(e.id)", body) } else { saved = try await Core.send("POST", "/entries", body) }
                vault.didSave(saved)
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

/// One request per website, shared by the preview and the save.
@MainActor private final class DraftIcon {
    private var current: (origin: String, task: Task<String, Never>)?
    func load(_ origin: String) async -> String {
        if current?.origin != origin { current = (origin, Task { (try? await SiteIcons.load(origin)) ?? "" }) }
        return await current!.task.value
    }
    /// For saving: a slow site doesn't hold it up. Logins get a late icon from the list's own lookup.
    func soon(_ origin: String) async -> String {
        await withCheckedContinuation { done in
            var waiting = true
            let answer = { (icon: String) in if waiting { waiting = false; done.resume(returning: icon) } }
            Task { answer(await load(origin)) }
            Task { try? await Task.sleep(for: .milliseconds(1500)); answer("") }
        }
    }
}

/// `initial={{opacity: 0, y: 4}}` over 0.18 s, each time the identity changes.
private struct FadeUp: ViewModifier {
    @State private var on = Motion.reduced
    func body(content: Content) -> some View {
        content.opacity(on ? 1 : 0).offset(y: on ? 0 : 4).onAppear { withAnimation(Motion.ease(0.18)) { on = true } }
    }
}

/// Two columns by share.
struct SplitRow: Layout {
    var left: CGFloat, right: CGFloat, gap: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 300, height: subviews.map { $0.sizeThatFits(ProposedViewSize(width: 100, height: nil)).height }.max() ?? 0)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = (b.width - gap) * left / (left + right)
        subviews[0].place(at: b.origin, proposal: ProposedViewSize(width: w, height: b.height))
        subviews[1].place(at: CGPoint(x: b.minX + w + gap, y: b.minY), proposal: ProposedViewSize(width: b.width - gap - w, height: b.height))
    }
}

// ------------------------------------------------------------------- codes

/// Recovery codes as one block per code: Return adds a block, Delete on an empty one removes it,
/// and pasting several codes splits them into blocks. Stored one code per line.
private struct CodeBlocks: View {
    var value: String
    var change: (String) -> Void
    private var codes: [String] { value.components(separatedBy: "\n") }
    private func update(_ next: [String], focus: Int? = nil) { change(next.joined(separator: "\n")); if let focus { focusControl("code:\(focus)") } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AutoGrid(min: 0, gap: 8, fixed: 2) {
                ForEach(Array(codes.enumerated()), id: \.offset) { i, code in
                    CodeBlock(index: i, code: code, removable: codes.count > 1,
                              set: { v in var c = codes; guard i < c.count else { return }; c[i] = v; update(c) },
                              enter: { var c = codes; c.insert("", at: i + 1); update(c, focus: i + 1) },
                              remove: { var c = codes; c.remove(at: i); update(c) },
                              erase: { guard codes.count > 1 else { return }; var c = codes; c.remove(at: i); update(c, focus: max(0, i - 1)) },
                              paste: { text in
                                  let parts = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                                  guard !parts.isEmpty else { return }
                                  update(Array(codes[..<i]) + (code.isEmpty ? [] : [code]) + parts + Array(codes[(i + 1)...]), focus: i + parts.count - (code.isEmpty ? 1 : 0))
                              })
                }
            }
            Btn("Add code", .ghost, .sm, icon: Glyph("Plus", 14)) { update(codes + [""], focus: codes.count) }
        }
    }
}

private struct CodeBlock: View {
    var index: Int, code: String, removable: Bool
    var set: (String) -> Void
    var enter: () -> Void, remove: () -> Void, erase: () -> Void, paste: (String) -> Void
    @State private var hover = false
    @State private var focused = false
    @State private var on = Motion.reduced
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 0) {
            Txt("\(index + 1)", 11.5, 400, pal.text4, tabular: true).frame(width: 30)
            Input("Recovery code \(index + 1)", text: Binding { code } set: { set($0) }, mono: true, bare: true, key: "code:\(index)", height: 34, padLeft: 0, padRight: 30, onFocus: { focused = $0 }, onSubmit: enter)
                .environment(\.fieldKeys, FieldKeys(erase: erase, paste: paste))
        }
        .padding(1)
        .box(focused ? pal.bg : pal.subtle, border: focused ? pal.text3 : pal.border, radius: 10)
        .overlay(alignment: .trailing) {
            if removable {
                Press(label: "Remove code \(index + 1)", radius: 6, action: remove) { s in
                    Icon("X", 13).foregroundStyle((s.hover ? pal.danger : pal.text4).color).frame(width: 22, height: 22)
                        .box(s.down ? pal.danger.alpha(0.18) : s.hover ? pal.danger.alpha(0.1) : .clear, radius: 6).opacity(hover || s.focus ? 1 : 0).animation(Motion.quick, value: hover)
                }
                .padding(.trailing, 7)
            }
        }
        .animation(Motion.quick, value: focused)
        .hover($hover)
        .opacity(on ? 1 : 0).scaleEffect(on ? 1 : 0.96)
        .onAppear { withAnimation(Motion.smooth) { on = true } }
    }
}

// -------------------------------------------------------------------- icon

/// The item's picture: upload an image, use the website's own icon, pick one, or go back to the letter.
private struct IconPicker: View {
    var icon: String, title: String, type: EntryType, url: String
    var change: (String) -> Void
    @State private var open = false
    @State private var choosing = false
    @State private var busy = false
    @State private var hover = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal

    private static let colors = CategoryColors.all.filter { $0.name != "rose" }
    private var tint: String? { icon.hasPrefix("tint:") ? String(icon.dropFirst(5)) : nil }
    private var picture: Bool { !icon.isEmpty && icon != "none" && tint == nil }

    var body: some View {
        Press(label: icon.isEmpty || icon == "none" ? "Add icon" : "Change icon", disabled: busy, scale: 0.94, radius: 14, expanded: open, onDown: true, action: { open.toggle() }) { s in
            Monogram(title: title.isEmpty ? "?" : title, icon: icon, size: .editor)
                .overlay { if s.hover { RoundedRectangle(cornerRadius: 12, style: .circular).strokeBorder(pal.borderStrong.color, lineWidth: 1) } }
                .frame(width: 44, height: 48, alignment: .top)
                .overlay(alignment: .bottomTrailing) {
                    Group { if busy { Spinner(size: 11) } else { Icon("Pencil", 11) } }
                        .foregroundStyle(pal.onPrimary.color).frame(width: 22, height: 22)
                        .background { Circle().fill(pal.primary.color).padding(1) }.overlay { Circle().strokeBorder(pal.bg.color, lineWidth: 2) }
                        .offset(x: 5, y: 5)
                }
        }
        .menu($open, "Item icon", align: .start,
              swatches: Swatches(all: Self.colors.map { ($0.name.capitalized, $0.color) } + [("No colour", nil)], selected: tint.map { t in Self.colors.firstIndex { $0.name == t } } ?? Self.colors.count) { i in
                  change(i < Self.colors.count ? "tint:\(Self.colors[i].name)" : "none")
              }) {
            var items: [MenuItem] = []
            if type.hasSite {
                items.append(MenuItem("Website icon", icon: Glyph("Globe", 15)) {
                    if url.trimmingCharacters(in: .whitespaces).isEmpty { app.toast("Add the website address first, then pick this again.", error: true) } else { run("Website icon added") { try await SiteIcons.load(url) } }
                })
            }
            items.append(MenuItem("Choose icon…", icon: Glyph("Shapes", 15)) { choosing = true })
            items.append(MenuItem("Upload image…", icon: Glyph("ImageUp", 15), action: upload))
            if picture { items.append(MenuItem("Remove", icon: Glyph("Trash2", 15), danger: true, separator: true) { change("none") }) }
            return items
        }
        .layer(choosing) { _ in
            IconChooser(color: CategoryColors.named(tint) ?? RGBA(0x52525b), pick: { change($0); choosing = false }, upload: upload) { choosing = false }
        }
    }

    private func run(_ done: String, _ get: @escaping () async throws -> String) {
        busy = true
        Task {
            do { change(try await get()); app.toast(done) } catch { app.fail(error) }
            busy = false
        }
    }
    private func upload() {
        Task {
            guard let u = await Files.open([.png, .jpeg, .webP, .gif, .svg, .ico]) else { return }
            choosing = false
            run("Icon added") { try IconMaker.normalize(try Data(contentsOf: u)) }
        }
    }
}

private struct IconChooser: View {
    var color: RGBA
    var pick: (String) -> Void
    var upload: () -> Void
    var close: () -> Void
    @State private var query = ""
    @Environment(\.pal) private var pal
    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = q.isEmpty ? Icons.chooser : Icons.chooser.filter { "\($0[1]) \($0[2])".lowercased().contains(q.lowercased()) }
        Dialog("Choose an icon", width: 420, headBottom: 0, bodyPadding: EdgeInsets(top: 12, leading: 22, bottom: 22, trailing: 22), onClose: close) {
            VStack(spacing: 10) {
                Input("Search icons", text: $query, placeholder: "Search \(Icons.chooser.count) icons", auto: true, padLeft: 34)
                    .overlay(alignment: .leading) { Icon("Search", 15).foregroundStyle(pal.text4.color).padding(.leading, 11).allowsHitTesting(false) }
                ScrollView(.vertical) {
                    if shown.isEmpty {
                        Txt("No icons match “\(q)”.", 13, 400, pal.text3, align: .center).frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                            ForEach(shown, id: \.[0]) { i in
                                IconCell(name: i[0], label: i[1], color: color) { if let png = IconMaker.glyph(i[0], color) { pick(png) } }
                            }
                        }
                        .padding(EdgeInsets(top: 4, leading: 6, bottom: 6, trailing: 6))
                    }
                }
                .frame(height: 300)
                .padding(.horizontal, -6)
            }
        } foot: {
            Btn("Upload image", icon: Glyph("ImageUp", 15), action: upload)
            Spacer(minLength: 0)
            Btn("Cancel", action: close)
        }
    }
}

private struct IconCell: View {
    var name: String, label: String, color: RGBA
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: label, scale: 0.94, radius: 11, action: action) { s in
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { Icon(name, 20, color: color) }
                .box(color.oklab(0.16, pal.bg), border: color.alpha(0.26), radius: 11)
                .scaleEffect(s.hover && !s.down && !Motion.reduced ? 1.08 : 1).animation(Motion.smooth, value: s.hover)
        }
        .help(label)
    }
}

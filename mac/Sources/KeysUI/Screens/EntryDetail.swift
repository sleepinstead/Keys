import SwiftUI

private let mask = String(repeating: "•", count: 12)

struct EntryDetail: View {
    var id: String
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var entry: Entry?
    @State private var rating: Strength?
    @State private var error: String?
    @State private var history = false
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow

    private struct Key: Hashable { var id: String, version: Int }

    var body: some View {
        ZStack {
            if let error {
                Txt(error, 13, 500, pal.dangerText)
            } else if let entry {
                page(entry)
                    // While the next item loads this one stays visible, but can't be acted on.
                    .allowsHitTesting(entry.id == id)
                    .environment(\.layerID, entry.id == id ? 0 : -1)
            } else {
                Waiting()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: Key(id: id, version: vault.detailVersion)) { await load() }
    }

    /// The item on screen stays until the next one and its rating have loaded, then they swap in one go.
    private func load() async {
        do {
            let next: Entry = try await Core.get("/entries/\(id)")
            var r: Strength?
            if next.type == .login, !next.password.isEmpty {
                r = try? await Core.send("POST", "/tools/strength", ["password": next.password, "userInputs": [next.username, next.title, hostname(next.url)]] as [String: Any])
            }
            if Task.isCancelled { return }
            if entry?.id != next.id { history = false }
            (error, entry, rating) = (nil, next, r)
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func favorite(_ e: Entry) {
        Task {
            do {
                let updated = try await vault.toggleFavorite(e.id, to: !e.favorite)
                vault.changed(updated)
                if id == updated.id { entry = updated }
            } catch { app.fail(error) }
        }
    }

    private func clearHistory(_ e: Entry) {
        Task {
            guard await app.confirm("Clear password history?", "Previous passwords for this item will be deleted. The current one stays.", "Clear history", danger: true) else { return }
            do {
                let cleared: Entry = try await Core.send("DELETE", "/entries/\(e.id)/history")
                if id == cleared.id { entry = cleared; history = false }
            } catch { app.fail(error) }
        }
    }

    // ---- layout

    @ViewBuilder private func page(_ e: Entry) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                if narrow { IconBtn("Back to list", Glyph("ArrowLeft", 18)) { vault.selected = nil } }
                Spacer(minLength: 0)
                IconBtn(e.favorite ? "Remove from favorites" : "Add to favorites", Glyph("Star"), tint: e.favorite ? pal.favorite : nil, fill: e.favorite ? pal.favorite : nil) { favorite(e) }
                if let href = safeHref(e.url) { IconBtn("Open \(hostname(e.url))", Glyph("ExternalLink")) { openLink(href) } }
                IconBtn("Edit", Glyph("Pencil"), shortcut: "E") { vault.openEditor(e) }
                pal.border.color.frame(width: 1, height: 20).padding(.horizontal, 4)
                IconBtn("Delete item", Glyph("Trash2"), danger: true) { Task { await vault.delete(e.id, title: e.title) } }
            }
            .padding(.leading, narrow ? 8 : 16).padding(.trailing, narrow ? 8 : 14)
            .frame(height: 55).padding(.bottom, 1).lineBelow(pal.border)
            DetailScroll(entry: e, rating: rating, history: $history, clearHistory: { clearHistory(e) }) { next in
                vault.changed(next)
                if id == next.id { entry = next }
            }
                .id(e.id)
                .transition(Motion.reduced ? .identity : .asymmetric(insertion: .offset(y: 4).combined(with: .opacity).animation(Motion.ease(0.18)), removal: .identity))
        }
        .animation(Motion.quick, value: e.id)
    }
}

/// First open only: the spinner waits a moment, so quick loads never flash it.
private struct Waiting: View {
    @State private var on = false
    @Environment(\.pal) private var pal
    var body: some View {
        Spinner(size: 18).foregroundStyle(pal.text3.color).opacity(on ? 1 : 0).onAppear { withAnimation(Motion.reduced ? nil : Motion.ease(0.2)?.delay(0.25)) { on = true } }
    }
}

private struct DetailScroll: View {
    var entry: Entry
    var rating: Strength?
    @Binding var history: Bool
    var clearHistory: () -> Void
    var changed: (Entry) -> Void
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    @Environment(\.windowSize) private var win

    private var category: Category? { vault.categories.first { $0.id == entry.categoryId } }
    private var hasSecret: Bool { entry.type == .login || entry.type == .apiKey }
    private var codes: [String] { entry.codes.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    var body: some View {
        let e = entry
        GeometryReader { geo in
            let gutter = narrow ? 16 : pageGutter(win), split = geo.size.width > 860
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(spacing: 16) {
                        if !vault.settings.hideIcons[e.type] { Monogram(title: e.title, icon: e.icon, size: .lg) }
                        VStack(alignment: .leading, spacing: 7) {
                            Heading(e.title, 22, 650, ls: -0.02)
                            HStack(spacing: 6) {
                                Badge(text: e.type.one)
                                if vault.settings.categoriesEnabled, let c = category { Badge(text: c.name, icon: AnyView(FolderIcon(color: c.color, size: 12))) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if split {
                        MainSide(side: 300, gap: 28) { main(e) } aside: { VStack(spacing: 12) { side(e) } }
                    } else {
                        VStack(alignment: .leading, spacing: 4) { main(e); AutoGrid(min: 240, gap: 12) { side(e) } }
                    }
                }
                .frame(maxWidth: 1160, alignment: .leading)
                .padding(EdgeInsets(top: narrow ? 20 : 28, leading: gutter, bottom: narrow ? 40 : 48, trailing: gutter))
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder private func main(_ e: Entry) -> some View {
        let href = safeHref(e.url), host = hostname(e.url)
        VStack(alignment: .leading, spacing: 0) {
            if let b = e.breach, b.count > 0 {
                Notice(tone: .bad, icon: "TriangleAlert", bold: "This password appears in data breaches.", text: " It’s been seen \(b.count.formatted()) times in leaked password lists. Change it on the site, then update it here.").padding(.bottom, 16)
            }
            let details = e.type.fields.filter { !(e.details[$0.id] ?? "").isEmpty }
            if !e.customFields.isEmpty || !details.isEmpty || e.type.hasSite && !(e.username.isEmpty && e.password.isEmpty && e.url.isEmpty && e.totp.isEmpty && codes.isEmpty) {
                Group_ {
                    ForEach(details) { f in
                        let v = e.details[f.id] ?? ""
                        if f.secret { SecretRow(label: f.label, value: v, what: f.what) { EmptyView() } } else { PlainRow(label: f.label, value: v, what: f.what) }
                    }
                    if e.type.hasSite, !e.username.isEmpty { PlainRow(label: e.type.usernameLabel, value: e.username, what: e.type.usernameLabel.lowercased()) }
                    if hasSecret, !e.password.isEmpty {
                        SecretRow(label: e.type.passwordLabel, value: e.password, what: e.type.passwordLabel.lowercased()) {
                            if e.type == .login, let r = rating { TipBadge(text: StrengthWords.words[r.score], tone: StrengthWords.color(StrengthWords.tone(r.score)), tip: "Takes \(r.crackTime) to crack") }
                        }
                    }
                    if e.type == .login, !e.totp.isEmpty { TotpRow(key: e.totp) }
                    if e.type == .recovery, !codes.isEmpty { CodesRow(codes: codes) }
                    if e.type.hasSite, !e.url.isEmpty {
                        DetailRow(label: e.type.urlLabel) {
                            if let href { LinkText(host) { openLink(href) } } else { Txt(e.url, 14.5).textSelection(.enabled) }
                        } actions: {
                            CopyBtn("Copy \(e.type.urlLabel.lowercased())") { await app.copy(e.url, e.type.urlLabel.lowercased(), secret: false) }
                            if let href { IconBtn("Open \(host)", Glyph("ExternalLink")) { openLink(href) } }
                        }
                    }
                    if e.type.hasSite {
                        ForEach(Array(e.urls.enumerated()), id: \.offset) { _, u in
                            DetailRow(label: e.type.urlLabel) {
                                if let to = safeHref(u) { LinkText(hostname(u)) { openLink(to) } } else { Txt(u, 14.5).textSelection(.enabled) }
                            } actions: {
                                CopyBtn("Copy \(e.type.urlLabel.lowercased())") { await app.copy(u, e.type.urlLabel.lowercased(), secret: false) }
                            }
                        }
                    }
                    ForEach(e.customFields) { f in
                        let label = f.label.isEmpty ? "Field" : f.label
                        if f.hidden { SecretRow(label: label, value: f.value, what: label.lowercased()) { EmptyView() } } else { PlainRow(label: label, value: f.value, what: label.lowercased()) }
                    }
                }
                .id(e.id)
            }
            if !e.notes.isEmpty {
                Group_ {
                    VStack(alignment: .leading, spacing: 6) {
                        Txt(e.type.notesLabel, 12.5, 500, pal.text3)
                        Txt(e.notes, 14, 400, pal.text2, lh: 1.6).textSelection(.enabled).frame(maxWidth: 68 * ("0" as NSString).size(withAttributes: [.font: Type.ns(14)]).width, alignment: .leading)
                    }
                    .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: 16))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !e.passkeys.isEmpty {
                Group_ {
                    ForEach(e.passkeys) { p in
                        DetailRow(label: "Passkey · \(formatDate(p.createdAt))") {
                            Txt([p.userName.isEmpty ? p.userDisplayName : p.userName, p.rpId].filter { !$0.isEmpty }.joined(separator: " · "), 14.5).textSelection(.enabled)
                        } actions: {
                            IconBtn("Delete passkey for \(p.rpId)", Glyph("Trash2")) { removePasskey(p) }
                        }
                    }
                }
            }
            FilesGroup(entry: e, changed: changed)
            if !e.history.isEmpty {
                Group_ {
                    VStack(spacing: 0) {
                        Press(label: "Password history", radius: 0, ring: false, expanded: history, action: { history.toggle() }) { s in
                            HStack(spacing: 8) {
                                Txt("Password history", 14, 550)
                                Badge(text: "\(e.history.count)")
                                Spacer(minLength: 0)
                                Icon("ChevronDown", 16).foregroundStyle(pal.text3.color).rotationEffect(.degrees(history ? 180 : 0)).animation(Motion.quick, value: history)
                            }
                            .padding(.leading, 16).padding(.trailing, 14).frame(height: 48)
                            .background((s.hover ? pal.subtle : .clear).color)
                            .overlay { if s.focus { RoundedRectangle(cornerRadius: 15, style: .circular).strokeBorder(pal.text3.color, lineWidth: 2) } }
                        }
                        Reveal(history) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(e.history.enumerated()), id: \.offset) { _, h in
                                    pal.border.color.frame(height: 1)
                                    SecretRow(label: "Used until \(formatDate(h.changedAt))", value: h.password, what: "old password") { EmptyView() }
                                }
                                pal.border.color.frame(height: 1)
                                ClearHistory(action: clearHistory).padding(.vertical, 8).padding(.horizontal, 10)
                            }
                        }
                    }
                }
            }
        }
    }

    private func removePasskey(_ p: Passkey) {
        Task {
            guard await app.confirm("Delete the passkey for \(p.rpId)?", "You won’t be able to sign in with it any more. Remove it from the website too.", "Delete passkey", danger: true) else { return }
            do { changed(try await Core.send("DELETE", "/entries/\(entry.id)/passkeys/\(p.credentialId)")) } catch { app.fail(error) }
        }
    }

    @ViewBuilder private func side(_ e: Entry) -> some View {
        let href = safeHref(e.url)
        let number = e.type == .card ? e.details["number"] ?? "" : ""
        if hasSecret && !(e.username.isEmpty && e.password.isEmpty && e.totp.isEmpty) || !number.isEmpty || href != nil {
            SideCard("Quick actions") {
                VStack(spacing: 6) {
                    if !e.username.isEmpty, e.type.hasSite {
                        let what = e.type.usernameLabel.lowercased()
                        QuickAction(title: "Copy \(what)", icon: "Copy") { await app.copy(e.username, what, secret: false) }
                    }
                    if hasSecret, !e.password.isEmpty {
                        let what = e.type.passwordLabel.lowercased()
                        QuickAction(title: "Copy \(what)", icon: "KeyRound") { await app.copy(e.password, what) }
                    }
                    if e.type == .login, !e.totp.isEmpty {
                        QuickAction(title: "Copy two-factor code", icon: "Timer") { if let c = Totp.code(e.totp) { await app.copy(c.code, "two-factor code") } else { false } }
                    }
                    if !number.isEmpty { QuickAction(title: "Copy card number", icon: "CreditCard") { await app.copy(number, "card number") } }
                    if let href { QuickAction(title: "Open \(hostname(e.url))", icon: "ExternalLink") { openLink(href); return false } }
                }
            }
        }
        if hasSecret, !e.password.isEmpty {
            SideCard("Security") {
                VStack(spacing: 10) {
                    if e.type == .login {
                        SideRow("Strength") { if let r = rating { Badge(text: StrengthWords.words[r.score], tone: StrengthWords.color(StrengthWords.tone(r.score))) } else { Txt("…", 13, 500) } }
                        if let r = rating { SideRow("Time to crack", r.crackTime) }
                        SideRow("Breaches") {
                            if let b = e.breach { if b.count > 0 { Badge(text: "Seen \(b.count.formatted())×", tone: Badge.bad) } else { Badge(text: "Not found", tone: Badge.good) } } else { Txt("Not checked", 13, 500, pal.text4) }
                        }
                    }
                    SideRow(e.type == .apiKey ? "Secret changed" : "Password changed", timeAgo(e.passwordUpdatedAt))
                    SideRow("Previous \(e.type == .apiKey ? "secrets" : "passwords")", "\(e.history.count)")
                }
            }
        }
        SideCard("Details") {
            VStack(spacing: 10) {
                SideRow("Type", e.type.one)
                if vault.settings.categoriesEnabled { SideRow("Category") { if let c = category { Txt(c.name, 13, 500, align: .trailing) } else { Txt("None", 13, 500, pal.text4) } } }
                SideRow("Favorite", e.favorite ? "Yes" : "No")
                if !e.customFields.isEmpty { SideRow("Extra fields", "\(e.customFields.count)") }
                SideRow("Last edited", timeAgo(e.updatedAt))
                SideRow("Created", formatDate(e.createdAt))
            }
        }
    }
}

private struct ClearHistory: View {
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: "Clear history", scale: 0.97, action: action) { s in
            HStack(spacing: 6) { Icon("Trash2", 14); Txt("Clear history", 13, 550, pal.dangerText) }
                .foregroundStyle(pal.dangerText.color).padding(.horizontal, 12).frame(height: 32).box(s.hover ? pal.hover : .clear, radius: 8)
        }
    }
}

/// `.group`: a bordered box whose rows are separated by lines.
struct Group_<Content: View>: View {
    var fill: RGBA?
    var gap: CGFloat = 16
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    var body: some View {
        Lines(color: pal.border) { content }
            .padding(1)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .circular))
            .box(fill ?? pal.bg, border: pal.border, radius: 16)
            .padding(.bottom, gap)
    }
}

/// A `Group_` for lists that can run to thousands of rows: only those in view are built.
struct RowGroup<Item: Identifiable, Row: View>: View {
    var items: [Item]
    @ViewBuilder var row: (Item) -> Row
    @Environment(\.pal) private var pal
    var body: some View {
        Group_ {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { i in
                    if i.id != items.first?.id { pal.border.color.frame(height: 1) }
                    row(i)
                }
            }
        }
    }
}

/// Stacks its children with a one-pixel line above all but the first.
struct Lines<Content: View>: View {
    var color: RGBA
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { _VariadicView.Tree(Root(color: color)) { content } }
    }
    private struct Root: _VariadicView_MultiViewRoot {
        var color: RGBA
        func body(children: _VariadicView.Children) -> some View {
            ForEach(children) { c in
                if c.id != children.first?.id { color.color.frame(height: 1) }
                c
            }
        }
    }
}

struct Notice: View {
    enum Tone { case plain, warn, bad }
    var tone: Tone = .plain
    var icon: String?
    var bold: String?
    var text: String
    @Environment(\.pal) private var pal
    var body: some View {
        let ink = tone == .bad ? pal.dangerText : tone == .warn ? pal.warnText : pal.text2
        HStack(alignment: .top, spacing: 10) {
            if let icon { Icon(icon, 16).foregroundStyle(ink.color).padding(.top, 2) }
            Txt((bold.map { Text($0).font(Font(Type.ns(13, 600) as CTFont)).foregroundColor(pal.text.color) } ?? Text("")) + Text(text), 13, 400, pal.text2, lh: 1.5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .box(tone == .bad ? pal.dangerSoft : tone == .warn ? pal.warnSoft : pal.subtle, border: tone == .bad ? pal.dangerLine : tone == .warn ? pal.warnLine : pal.border, radius: 12)
    }
}

// ------------------------------------------------------------------- rows

struct DetailRow<Extra: View, Value: View, Actions: View>: View {
    var label: String
    @ViewBuilder var extra: Extra
    @ViewBuilder var value: Value
    @ViewBuilder var actions: Actions
    @State private var hover = false
    @State private var within = FocusWithin()
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    init(label: String, @ViewBuilder extra: () -> Extra, @ViewBuilder value: () -> Value, @ViewBuilder actions: () -> Actions) { (self.label, self.extra, self.value, self.actions) = (label, extra(), value(), actions()) }
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) { Txt(label, 12.5, 500, pal.text3); extra }
                value
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) { actions }.opacity(hover || narrow || within.count > 0 ? 1 : 0)
        }
        .padding(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 10))
        .frame(minHeight: 60)
        .background((hover ? pal.subtle : .clear).color)
        .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: hover)
        .contentShape(Rectangle())
        .hover($hover)
        .environment(\.focusWithin, within)
    }
}
extension DetailRow where Extra == EmptyView {
    init(label: String, @ViewBuilder value: () -> Value, @ViewBuilder actions: () -> Actions) { self.init(label: label, extra: { EmptyView() }, value: value, actions: actions) }
}

struct MaskedText: View {
    var size: CGFloat = 14.5, count = 12
    @Environment(\.pal) private var pal
    var body: some View { Txt(String(repeating: "•", count: count), size, 400, pal.text3, ls: 0.14, lines: 1).accessibilityLabel("Hidden") }
}

struct SecretText: View {
    var value: String
    var size: CGFloat = 14.5
    var lines: Int?
    @Environment(\.pal) private var pal
    var body: some View { Txt(secretText(value, base: pal.text, pal), size, 400, pal.text, ls: 0.01, mono: true, lines: lines).textSelection(.enabled) }
}

private struct SecretRow<Extra: View>: View {
    var label: String, value: String, what: String
    @ViewBuilder var extra: Extra
    @State private var shown = false
    @Environment(AppModel.self) private var app
    var body: some View {
        DetailRow(label: label) { extra } value: {
            if shown { SecretText(value: value) } else { MaskedText() }
        } actions: {
            IconBtn(shown ? "Hide \(what)" : "Reveal \(what)", Glyph(shown ? "EyeOff" : "Eye")) { shown.toggle() }
            CopyBtn("Copy \(what)") { await app.copy(value, what) }
        }
        .onChange(of: value) { _, _ in shown = false }
    }
}

private struct PlainRow: View {
    var label: String, value: String, what: String
    @Environment(AppModel.self) private var app
    var body: some View {
        DetailRow(label: label) { Txt(value.isEmpty ? " " : value, 14.5).textSelection(.enabled) } actions: { CopyBtn("Copy \(what)") { await app.copy(value, what, secret: false) } }
    }
}

/// The live two-factor code, with a ring that empties as it runs out.
private struct TotpRow: View {
    var key: String
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        if Totp.code(key) == nil {
            DetailRow(label: "Two-factor code") { Txt("This key can’t be read. Edit the item and paste it again.", 14.5) } actions: { EmptyView() }
        } else {
            DetailRow(label: "Two-factor code") {
                TimelineView(.periodic(from: .now, by: 0.25)) { t in
                    let ms = t.date.timeIntervalSince1970 * 1000, now = Totp.code(key, at: ms), period = now?.period ?? 30, code = now?.code ?? ""
                    let left = period - (ms / 1000).truncatingRemainder(dividingBy: period), low = left <= 5, half = (code.count + 1) / 2
                    HStack(spacing: 12) {
                        Txt(code.count > 5 ? "\(code.prefix(half)) \(code.dropFirst(half))" : code, 17, 400, pal.text, ls: 0.04, mono: true, lines: 1).textSelection(.enabled)
                        HStack(spacing: 5) {
                            ZStack {
                                Circle().stroke(pal.border.color, lineWidth: 2)
                                Circle().trim(from: 0, to: left / period).stroke((low ? pal.dangerText : pal.text3).color, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                                    .animation(Motion.reduced ? nil : .linear(duration: 0.25), value: left)
                            }
                            .frame(width: 12, height: 12).frame(width: 16, height: 16)
                            Txt("\(Int(left.rounded(.up)))s", 12.5, 400, low ? pal.dangerText : pal.text3, tabular: true, lines: 1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            } actions: {
                CopyBtn("Copy two-factor code") { if let c = Totp.code(key) { await app.copy(c.code, "two-factor code") } else { false } }
            }
        }
    }
}

/// Files kept with the item: add, save to disk, remove.
private struct FilesGroup: View {
    var entry: Entry
    var changed: (Entry) -> Void
    @State private var busy = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        Group_ {
            ForEach(entry.attachments) { f in
                DetailRow(label: formatSize(f.size)) { Txt(f.name, 14.5).textSelection(.enabled) } actions: {
                    IconBtn("Save \(f.name)", Glyph("Download"), disabled: busy) { save(f) }
                    IconBtn("Delete \(f.name)", Glyph("Trash2"), disabled: busy) { remove(f) }
                }
            }
            if entry.attachments.count < maxFiles {
                Press(label: "Attach a file", disabled: busy, radius: 0, action: add) { s in
                    HStack(spacing: 10) { if busy { Spinner(size: 15) } else { Icon("Paperclip", 15) }; Txt("Attach a file", 13.5, 500, s.hover ? pal.text : pal.text3) }.foregroundStyle((s.hover ? pal.text : pal.text3).color)
                        .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).background((s.hover ? pal.subtle : .clear).color).animation(Motion.quick, value: s.hover)
                }
            }
        }
    }
    private struct Contents: Decodable { var name: String, data: String }
    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        Task { do { try await work() } catch { app.fail(error) }; busy = false }
    }
    private func add() {
        Task {
            guard let u = await Files.open([.item]) else { return }
            let name = u.lastPathComponent
            run {
                let data = try await Task.detached { try Data(contentsOf: u, options: .mappedIfSafe) }.value
                if data.count > maxFileBytes { throw APIError(message: "Files can be up to 10 MB", status: 0) }
                changed(try await Core.send("POST", "/entries/\(entry.id)/files", ["name": name, "data": data.base64EncodedString()]))
                app.toast("Attached \(name)")
            }
        }
    }
    private func save(_ f: Attachment) {
        run {
            let c: Contents = try await Core.get("/entries/\(entry.id)/files/\(f.id)")
            guard let data = Data(base64Encoded: c.data) else { throw APIError(message: "That file couldn’t be read", status: 0) }
            _ = try await Files.save(f.name, data)
        }
    }
    private func remove(_ f: Attachment) {
        Task {
            guard await app.confirm("Delete \(f.name)?", "The file is removed from this item. This can’t be undone.", "Delete file", danger: true) else { return }
            run { changed(try await Core.send("DELETE", "/entries/\(entry.id)/files/\(f.id)")) }
        }
    }
}

private struct CodesRow: View {
    var codes: [String]
    @State private var shown = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        DetailRow(label: "Recovery codes") { Badge(text: "\(codes.count)", height: 20, font: 11.5) } value: {
            if shown {
                AutoGrid(min: 150, gap: 6, fit: false) {
                    ForEach(Array(codes.enumerated()), id: \.offset) { i, c in
                        Press(label: "Copy code \(i + 1)", tip: Tip(text: "Copy code"), radius: 8, action: { Task { await app.copy(c, "code \(i + 1)") } }) { s in
                            HStack(spacing: 8) {
                                Txt("\(i + 1)", 11, 600, pal.text4).frame(minWidth: 14, alignment: .leading)
                                Txt(secretText(c, base: pal.text, pal), 13, 400, pal.text, ls: 0.01, mono: true).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 11).padding(.vertical, 7)
                            .box(pal.subtle, border: s.hover ? pal.borderStrong : pal.border, radius: 8)
                        }
                    }
                }
                .padding(.top, 6)
            } else { MaskedText() }
        } actions: {
            IconBtn(shown ? "Hide codes" : "Reveal codes", Glyph(shown ? "EyeOff" : "Eye")) { shown.toggle() }
            CopyBtn("Copy all codes") { await app.copy(codes.joined(separator: "\n"), "recovery codes") }
        }
    }
}

private struct TipBadge: View {
    var text: String, tone: RGBA, tip: String
    @State private var hover = false
    @State private var box = AnchorBox()
    var body: some View {
        Badge(text: text, tone: tone, height: 20, font: 11.5)
            .background(Focusable(state: FocusState2(), label: text, enabled: false, box: box))
            .hover($hover)
            .onChange(of: hover) { _, now in if now { TipCenter.shared.enter(Tip(text: tip), box.view) } else { TipCenter.shared.leave(box.view) } }
            .onDisappear { TipCenter.shared.leave(box.view) }
            .accessibilityHint(tip)
    }
}

/// `.row-link`: underlined 3 px below the baseline, with gaps around descenders.
private struct LinkText: View {
    var text: String
    var action: () -> Void
    @Environment(\.pal) private var pal
    init(_ t: String, action: @escaping () -> Void) { (text, self.action) = (t, action) }
    private func gaps(_ font: NSFont) -> [(CGFloat, CGFloat)] {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        var out: [(CGFloat, CGFloat)] = []
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let n = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: n), at = [CGPoint](repeating: .zero, count: n), boxes = [CGRect](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &at)
            CTFontGetBoundingRectsForGlyphs(font as CTFont, .horizontal, glyphs, &boxes, n)
            for i in 0 ..< n where boxes[i].minY < -3 { out.append((at[i].x + boxes[i].minX - 1, at[i].x + boxes[i].maxX + 1)) }
        }
        return out
    }
    var body: some View {
        let font = Type.ns(14.5), base = Type.line(14.5, 1.45, mono: false).baseline
        Press(label: text, radius: 4, action: action) { s in
            Txt(text, 14.5, lines: 1).overlay(alignment: .topLeading) {
                Canvas { ctx, size in
                    var x: CGFloat = 0
                    for g in gaps(font) + [(size.width, size.width)] {
                        if g.0 > x { ctx.fill(Path(CGRect(x: x, y: base + 3, width: g.0 - x, height: 1)), with: .color((s.hover ? pal.text : pal.borderStrong).color)) }
                        x = g.1
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityRemoveTraits(.isButton).accessibilityAddTraits(.isLink)
    }
}

// ------------------------------------------------------------------- side

struct SideCard<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    init(_ t: String, @ViewBuilder content: () -> Content) { (title, self.content) = (t, content()) }
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { SideTitle(title); content }
            .padding(EdgeInsets(top: 15, leading: 17, bottom: 17, trailing: 17))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .box(pal.bg, border: pal.border, radius: 16)
    }
}

struct SideRow<Value: View>: View {
    var label: String
    @ViewBuilder var value: Value
    @Environment(\.pal) private var pal
    init(_ l: String, @ViewBuilder value: () -> Value) { (label, self.value) = (l, value()) }
    var body: some View {
        HStack(spacing: 12) { Txt(label, 13, 400, pal.text3).fixedSize(); Spacer(minLength: 0); value }.frame(minHeight: 22).accessibilityElement(children: .combine)
    }
}
extension SideRow where Value == Txt { init(_ l: String, _ v: String) { self.init(l) { Txt(v, 13, 500, align: .trailing) } } }

/// A quick-action button. Copying briefly turns it into "Copied".
private struct QuickAction: View {
    var title: String, icon: String
    var run: () async -> Bool
    @State private var done = false
    @State private var timer: Task<Void, Never>?
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: done ? "Copied" : title, scale: 0.985, action: {
            Task {
                guard await run() else { return }
                done = true
                timer?.cancel()
                timer = Task { try? await Task.sleep(for: .seconds(1.4)); if !Task.isCancelled { done = false } }
            }
        }) { s in
            HStack(spacing: 6) {
                ZStack {
                    if done { Icon("Check", 14).foregroundStyle(pal.good.color).transition(Motion.reduced ? .identity : .asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity).animation(Motion.ease(0.26)), removal: .identity)) } else { Icon(icon, 14).transition(.identity) }
                }
                .frame(width: 14, height: 14)
                ZStack(alignment: .leading) {
                    if done { Txt("Copied", 13, 550, lines: 1).transition(Motion.reduced ? .identity : .asymmetric(insertion: .offset(y: 3).combined(with: .opacity).animation(Motion.ease(0.25)), removal: .identity)) } else { Txt(title, 13, 550, lines: 1).transition(.identity) }
                }
            }
            .foregroundStyle(pal.text.color)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading).frame(height: 32)
            .box(s.hover ? pal.subtle : pal.bg, border: s.hover ? pal.borderStrong : pal.border, radius: 8)
            .animation(Motion.quick, value: s.hover)
            .animation(Motion.quick, value: done)
        }
        .onDisappear { timer?.cancel() }
    }
}

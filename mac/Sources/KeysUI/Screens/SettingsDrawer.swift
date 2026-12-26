import SwiftUI

private let searchTerms: [(key: String, words: String)] = [
    ("appearance", "appearance theme system light dark mode"),
    ("icons", "icons website favicons logins notes API keys recovery codes cards identities"),
    ("credential", "change unlock method master password PIN none credential emergency kit recovery key forgot print"),
    ("locking", "locking"),
    ("pin", "unlock with a PIN quick unlock setup change master password"),
    ("mac", "this Mac menu bar icon search shortcut global hotkey open at login start"),
    ("audit", "security audit"),
    ("storage", "database file location path connect move create new empty database erase wipe iCloud Google Drive"),
    ("sharing", "your other devices computers sync shared conflicts conflicting copy merge"),
    ("backup", "backup import export restore download encrypted JSON CSV Bitwarden Firefox Safari Chrome LastPass 1Password KeePass automatic backups copies"),
    ("categories", "categories folders manage rename create delete add recolour organize"),
    ("browser", "browser extension connect pair code disconnect Chrome Edge Brave Chromium autofill"),
    ("updates", "updates check for updates version install new release"),
]
/// Which sections and rows a settings search leaves on screen.
enum SettingsSearch {
    static func terms(_ query: String) -> [String] { query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
    static func rows(_ terms: [String], _ title: String, _ rows: [(String, String)]) -> Set<String> {
        Set(rows.filter { r in terms.allSatisfy { "\(title) \(r.1)".lowercased().contains($0) } }.map(\.0))
    }
    static func locking(_ terms: [String]) -> Set<String> {
        rows(terms, "locking", [("automatic", "automatic unlock open without master password PIN"), ("idle", "lock after inactivity idle timeout"),
                                ("background", "lock in the background switch tabs minimise minimize window"), ("sleep", "lock when this computer sleeps sleep wake lid"), ("touch", "unlock with Touch ID fingerprint"), ("clipboard", "clear copied secrets passwords codes clipboard")])
    }
    static func audit(_ terms: [String]) -> Set<String> { rows(terms, "security audit", [("age", "flag passwords older than age outdated"), ("breach", "breach checking Have I Been Pwned")]) }
    static func sections(_ terms: [String]) -> Set<String> {
        Set(searchTerms.filter { s in
            switch s.key {
            case "locking": !locking(terms).isEmpty
            case "audit": !audit(terms).isEmpty
            default: terms.allSatisfy { s.words.lowercased().contains($0) }
            }
        }.map(\.key))
    }
}

// ------------------------------------------------------------------- parts

/// A bordered group of rows, each at least 60 high with its divider counted in.
struct SetGroup<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(spacing: 0) { _VariadicView.Tree(Rows(line: pal.border)) { content } }
            .padding(1).clipShape(RoundedRectangle(cornerRadius: 16, style: .circular)).box(pal.subtle, border: pal.border, radius: 16)
    }
    private struct Rows: _VariadicView_MultiViewRoot {
        var line: RGBA
        func body(children: _VariadicView.Children) -> some View {
            ForEach(children) { c in
                let first = c.id == children.first?.id
                if !first { line.color.frame(height: 1) }
                c.padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14)).frame(minHeight: first ? 60 : 59)
            }
        }
    }
}
struct SetRow<Trailing: View>: View {
    var label: String, desc: String?, lead: AnyView?
    @ViewBuilder var trailing: Trailing
    @Environment(\.pal) private var pal
    init(_ label: String, _ desc: String? = nil, lead: AnyView? = nil, @ViewBuilder trailing: () -> Trailing) { (self.label, self.desc, self.lead, self.trailing) = (label, desc, lead, trailing()) }
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { lead; Txt(label, 14, 550) }
                if let desc { Txt(desc, 12.5, 400, pal.text3) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
    }
}
private struct Section_<Content: View>: View {
    var key: String, title: String, lede: String?
    var visible: Set<String>, first: String?
    @ViewBuilder var content: Content
    @Environment(\.pal) private var pal
    init(_ key: String, _ title: String, _ lede: String? = nil, in visible: Set<String>, first: String?, @ViewBuilder content: () -> Content) {
        (self.key, self.title, self.lede, self.visible, self.first, self.content) = (key, title, lede, visible, first, content())
    }
    var body: some View {
        if visible.contains(key) {
            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) { Heading(title, 14, 650); if let lede { Txt(lede, 12.5, 400, pal.text3, lh: 1.5) } }
                content
            }
            // A section scrolled to stops 16 points below the edge.
            .padding(.top, 16).id("section:" + key).padding(.top, first == key ? -16 : 8)
            .accessibilityElement(children: .contain).accessibilityLabel(title)
        }
    }
}

struct RevealHead: View {
    var label: String
    @Binding var show: Bool
    var tall = false
    @Environment(\.pal) private var pal
    var body: some View {
        ZStack {
            Txt(label, 13, 550).accessibilityHidden(true)
            HStack {
                Spacer(minLength: 0)
                Press(label: show ? "Hide" : "Show", radius: 6, selected: show, action: { show.toggle() }) { s in
                    HStack(spacing: 5) { Icon(show ? "EyeOff" : "Eye", 14); Txt(show ? "Hide" : "Show", 12.5, 500, s.hover ? pal.text : pal.text3) }
                        .foregroundStyle((s.hover ? pal.text : pal.text3).color).padding(.horizontal, 6).padding(.vertical, 3).box(s.hover ? pal.hover : .clear, radius: 6)
                }
            }
        }
        .frame(height: tall ? 22.5 : 18)
    }
}

/// The current credential, in whatever form the vault uses: text or PIN boxes.
struct CredentialField: View {
    var credential: Credential, label: String
    @Binding var value: String
    var hint: String?
    var auto = false, center = true, tall = false
    var submit: () -> Void
    var body: some View {
        Field(label, hint: hint, center: center, tall: tall && !credential.isPin) {
            if credential.isPin { DigitField(label, length: credential.length ?? 6, value: $value, auto: auto, small: true, center: center, onSubmit: submit) } else { Input(label, text: $value, secure: true, auto: auto, onSubmit: submit) }
        }
    }
}
func weakPin(_ pin: String, _ length: Int) -> Bool { pin.count == length && Core.call("pin_problem", ["pin": pin, "length": length]) is String }

/// A new PIN and its confirmation, with a reveal toggle and a weak-PIN check.
struct NewPinFields: View {
    var id: String, length: Int, auto = false
    @Binding var value: String
    @Binding var again: String
    var submit: () -> Void
    @State private var show = false
    @Environment(\.pal) private var pal
    var body: some View {
        let complete = value.count == length, weak = weakPin(value, length), mismatch = again.count == length && again != value
        VStack(spacing: 16) {
            VStack(spacing: 7) {
                RevealHead(label: "New PIN", show: $show)
                DigitField("New \(length)-digit PIN", length: length, value: Binding { value } set: { value = $0; if $0.count < length { again = "" } }, masked: !show, invalid: weak, auto: auto, small: true, key: id + "-new", onSubmit: submit) { v in
                    if !weakPin(v, length) { DispatchQueue.main.async { focusControl(id + "-again") } }
                }
                if weak { Txt("Too easy to guess. Avoid patterns like 1234, repeats and years.", 12.5, 400, pal.dangerText, align: .center) }
            }
            Field("Enter it again", hint: mismatch ? "The two PINs don’t match." : nil, bad: true, center: true) {
                DigitField("Confirm PIN", length: length, value: $again, masked: !show, invalid: mismatch, disabled: !complete || weak, small: true, key: id + "-again", onSubmit: submit)
            }
        }
    }
}

// ------------------------------------------------------------------ drawer

struct SettingsDrawer: View {
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var status: VaultStatus?
    @State private var browsers: [Browser]?
    @State private var query = ""
    @State private var searching = false
    @State private var dialog: Which?
    @State private var storageMode: StorageMode?
    @State private var merging: String?
    @State private var checking = false
    @State private var note = ""
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    private enum Which: String { case credential, kit, backups, touch, auto, pin, browser, export, `import`, categories }

    private var credential: Credential { status?.credential ?? Credential(type: "password") }
    private var terms: [String] { SettingsSearch.terms(query) }
    private var visible: Set<String> {
        var v = SettingsSearch.sections(terms)
        if status == nil { v.subtract(["credential", "storage", "sharing", "pin"]) }
        if status?.storage.isDefault == true { v.remove("sharing") }
        if credential.type != "password" { v.remove("pin") }
        if locking.isEmpty { v.remove("locking") }
        if app.updates.status == nil { v.remove("updates") }
        return v
    }
    private var locking: Set<String> { var r = SettingsSearch.locking(terms); if status == nil || credential.isNone { r.remove("automatic") }; if credential.isNone || !TouchID.available { r.remove("touch") }; return r }

    var body: some View {
        DialogLayer(place: .right, width: 400, label: "Settings", onClose: vault.closeSettings, returnFocus: narrow ? "menu" : "nav:" + vault.page.navKey) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Txt("Settings", 23, 650, lh: 1.2, ls: -0.035).accessibilityAddTraits(.isHeader).frame(maxWidth: .infinity, alignment: .leading)
                    IconBtn("Close", Glyph("X", 17), shortcut: "Esc", closes: true, action: vault.closeSettings)
                }
                .padding(EdgeInsets(top: 19, leading: 21, bottom: 14, trailing: 21))
                ScrollViewReader { scroll in
                    VStack(spacing: 0) {
                        search(scroll)
                        content(scroll).frame(maxHeight: .infinity)
                    }
                }
            }
            // Declared inside the drawer, whose own layer host draws them above it.
            .layer(dialog != nil) { _ in Held(dialog, content: show) }
            .layer(storageMode != nil) { _ in
                Held(storageMode) { mode in
                    if let status {
                        StorageDialog(mode: mode, storage: status.storage, credential: status.credential, onClose: { storageMode = nil }) { next in
                            storageMode = nil
                            if mode == .move { refresh(); app.toast("Moved to \(next.storage.fileName)") } else { app.locked() }
                        }
                    }
                }
            }
        }
        .task {
            async let s: VaultStatus? = try? await Core.get("/status")
            async let b: [Browser]? = try? await Core.get("/browsers")
            let (st, list) = await (s, b)
            status = st
            browsers = list ?? []
        }
        .onAppear { ThisMac.shared.refreshLogin(); app.refreshTouch() }
        .onChange(of: vault.connectBrowser, initial: true) { _, on in if on { query = ""; dialog = .browser } }
    }

    private func search(_ scroll: ScrollViewProxy) -> some View {
        let reset = { scroll.scrollTo("settings-top", anchor: .top) }
        return Input("Search settings", text: Binding { query } set: { query = $0; reset() }, placeholder: "Search settings", auto: vault.settingsTarget == nil && !vault.connectBrowser, bare: true, key: "settings-search", height: 39, padLeft: 37, padRight: 39, onFocus: { searching = $0 })
            .overlay(alignment: .leading) { Icon("Search", 16).foregroundStyle(pal.text3.color).padding(.leading, 12).allowsHitTesting(false) }
            .overlay(alignment: .trailing) { if !query.isEmpty { IconBtn("Clear settings search", Glyph("X", 14)) { query = ""; reset(); focusControl("settings-search") }.padding(.trailing, 4) } }
            .box(pal.subtle, border: searching ? pal.borderStrong : pal.border, radius: 12)
            .background { if searching { RoundedRectangle(cornerRadius: 15, style: .circular).inset(by: -3).fill(pal.text.alpha(0.07).color) } }
            .animation(Motion.quick, value: searching)
            .padding(.horizontal, 21).padding(.bottom, 16).lineBelow(pal.border).padding(.bottom, 2)
    }

    @ViewBuilder private func content(_ scroll: ScrollViewProxy) -> some View {
        if browsers == nil {
            Spinner().foregroundStyle(pal.text.color).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 56)
        } else {
            let on = visible, first = ["appearance", "icons", "credential", "locking", "pin", "mac", "audit", "browser", "storage", "sharing", "backup", "updates", "categories"].first(where: on.contains)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("settings-top")
                    if on.isEmpty {
                        VStack(spacing: 5) { Heading("No matching settings", 14, 650); Txt("Try a term like “theme”, “PIN”, or “backup”.", 12.5, 400, pal.text3, lh: 1.5).padding(.top, 3) }.frame(maxWidth: .infinity).padding(.vertical, 36)
                    }
                    sections(on, first)
                }
                .padding(EdgeInsets(top: 20, leading: 21, bottom: 24, trailing: 21))
            }
            .onAppear { if let t = vault.settingsTarget { DispatchQueue.main.async { scroll.scrollTo("section:" + t, anchor: .top) } } }
            .onChange(of: vault.settingsVisit) { _, _ in if let t = vault.settingsTarget { query = ""; DispatchQueue.main.async { scroll.scrollTo("section:" + t, anchor: .top) } } }
        }
    }

    @ViewBuilder private func sections(_ on: Set<String>, _ first: String?) -> some View {
        let s = vault.settings
        Section_("appearance", "Appearance", in: on, first: first) {
            SetGroup { SetRow("Theme") { Segmented("Theme", [("system", "System"), ("light", "Light"), ("dark", "Dark")], value: s.appearance, small: true) { vault.patch(["appearance": $0]) } } }
        }
        Section_("icons", "Icons", "Kinds that are off show as plain text rows. Logins also fetch website icons.", in: on, first: first) {
            AutoGrid(min: 0, gap: 8, fixed: 2) { ForEach(EntryType.allCases, id: \.self) { t in IconChip(title: t.many, on: !s.hideIcons[t]) { vault.patch(["hideIcons": [t.rawValue: !s.hideIcons[t]]]) } } }
                .accessibilityElement(children: .contain).accessibilityLabel("Show icons for")
        }
        Section_("credential", credential.isPin ? "Unlock PIN" : credential.isNone ? "Unlock method" : "Master password", in: on, first: first) {
            SetGroup {
                SetRow(credential.isNone ? "No password or PIN" : credential.isPin ? "\(credential.length ?? 6)-digit PIN" : "Unlocks with a master password",
                       credential.isNone ? "Anyone with access to Keys or a copy of this database can open it." : status?.recoveryKit == true ? "If you forget it, only your emergency kit can open your vault." : "Can’t be recovered if you forget it.") { Btn("Change", .outline, .sm) { dialog = .credential } }
                if !credential.isNone {
                    let on = status?.recoveryKit == true
                    SetRow("Emergency kit", on ? "Your recovery key can open this vault." : "A printed key that opens your vault if you forget your \(credential.name).") {
                        HStack(spacing: 6) {
                            if on { Btn("Remove", .outline, .sm, label: "Remove emergency kit", action: removeKit) }
                            Btn(on ? "New kit" : "Create", .outline, .sm, label: on ? "New emergency kit" : "Create an emergency kit") { dialog = .kit }
                        }
                    }
                }
            }
        }
        Section_("locking", "Locking", in: on, first: first) {
            SetGroup {
                if locking.contains("automatic"), let status {
                    SetRow("Open without a \(credential.name)", "Unlocks when you open Keys on this computer. After locking, you can reopen it in one click.") {
                        Switch("Open without a \(credential.name)", on: status.autoUnlock) { if $0 { dialog = .auto } else { autoOff() } }
                    }
                }
                if locking.contains("touch") {
                    SetRow("Unlock with Touch ID", "Uses the fingerprints on this Mac.") { Switch("Unlock with Touch ID", on: app.touchOn) { if $0 { dialog = .touch } else { app.turnTouchOff() } } }
                }
                if locking.contains("idle") { select("Lock after inactivity", nil, [(1, "1 min"), (5, "5 min"), (15, "15 min"), (30, "30 min"), (60, "1 hr"), (240, "4 hr")], s.autoLockMinutes, "autoLockMinutes") }
                if locking.contains("background") { select("Lock in the background", "Starts when you hide, cover or minimise the window", [(0, "Never"), (10, "10 sec"), (60, "1 min"), (300, "5 min")], s.lockOnHiddenSeconds, "lockOnHiddenSeconds") }
                if locking.contains("sleep") {
                    SetRow("Lock when this computer sleeps", "So it’s locked when you come back.") { Switch("Lock when this computer sleeps", on: s.lockOnSleep) { vault.patch(["lockOnSleep": $0]) } }
                }
                if locking.contains("clipboard") { select("Clear copied secrets", "Wipes passwords and codes from the clipboard", [(10, "10 sec"), (30, "30 sec"), (60, "1 min"), (120, "2 min"), (0, "Never")], s.clipboardClearSeconds, "clipboardClearSeconds") }
            }
        }
        Section_("pin", "Unlock with a PIN", "A quick way back in after Keys auto-locks.", in: on, first: first) {
            let pin = status?.pin
            SetGroup {
                SetRow(pin.map { "On with a \($0.length)-digit PIN" } ?? "Off", pin.map { $0.available ? "Ready the next time Keys locks" : "Unlock once with your master password to use it again" } ?? "Use your master password every time") {
                    HStack(spacing: 6) {
                        if pin != nil { Btn("Turn off", .outline, .sm, action: pinOff) }
                        Btn(pin != nil ? "Change" : "Set up", .outline, .sm, label: pin != nil ? "Change PIN" : "Set up a PIN") { dialog = .pin }
                    }
                }
            }
        }
        Section_("mac", "This Mac", "Quicker ways to get to Keys.", in: on, first: first) {
            let mac = ThisMac.shared
            SetGroup {
                SetRow("Show in the menu bar", "Closing the window then keeps Keys running.") { Switch("Show in the menu bar", on: mac.menuBar) { mac.setMenuBar($0) } }
                SetRow("Search shortcut", "Opens Keys search from any app.") {
                    Select("Search shortcut", ThisMac.shortcuts, value: mac.shortcut, compact: true) { if !mac.setShortcut($0) { app.toast("Another app already uses that shortcut", error: true) } }
                }
                SetRow("Open at login") { Switch("Open at login", on: mac.atLogin) { do { try mac.setAtLogin($0) } catch { app.fail(error) } } }
            }
        }
        Section_("audit", "Security audit", in: on, first: first) {
            let rows = SettingsSearch.audit(terms)
            SetGroup {
                if rows.contains("age") { select("Flag passwords older than", nil, [(90, "3 months"), (180, "6 months"), (365, "1 year"), (730, "2 years")], s.outdatedDays, "outdatedDays") }
                if rows.contains("breach") {
                    SetRow("Breach checking", "Looks up a 5-character hash prefix on Have I Been Pwned. Your passwords are never sent.") { Switch("Breach checking", on: s.breachCheckEnabled) { vault.patch(["breachCheckEnabled": $0]) } }
                }
            }
        }
        Section_("browser", "Browser extension", "Fill passwords in Chrome, Edge, Brave and other Chromium browsers.", in: on, first: first) {
            SetGroup {
                ForEach(browsers ?? []) { b in
                    SetRow(b.name, b.lastUsedAt.map { "Last used \(timeAgo($0))" } ?? "Connected \(timeAgo(b.createdAt))") { Btn("Disconnect", .outline, .sm, label: "Disconnect \(b.name)") { disconnect(b) } }
                }
                SetRow(browsers?.isEmpty == false ? "Connect another browser" : "Connect a browser", "The extension reads this database through Keys. Nothing is copied.") { Btn("Connect", .outline, .sm, label: "Connect a browser") { dialog = .browser } }
            }
        }
        if let storage = status?.storage {
            Section_("storage", "Database", "Keep the file anywhere: a folder, \(cloudFolders).", in: on, first: first) {
                VStack(spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Txt(breakable(shortPath(storage.path)), 12.5, 400, lh: 1.5, mono: true, lines: 2).frame(maxWidth: .infinity, alignment: .leading).help(storage.path)
                        Txt("\(storage.isDefault ? "Built-in" : "Your location") · \(formatSize(storage.size))", 12, 400, pal.text3, lines: 1).fixedSize()
                    }
                    .padding(.horizontal, 13).padding(.vertical, 9).box(pal.subtle, border: pal.border, radius: 10)
                    SetGroup {
                        SetRow("Connect a database", "Open a Keys file you already have.") { Btn("Connect", .outline, .sm, label: "Connect a database") { storageMode = .connect } }
                        SetRow("Move this database", "Copy everything to a new location and use it there.") { Btn("Move", .outline, .sm) { storageMode = .move } }
                        SetRow("New empty database", "Choose where to save the new file.") { Btn("Create", .outline, .sm) { storageMode = .create } }
                        SetRow("Erase this database", "Permanently delete everything in this file.") { Btn("Erase", .danger, .sm) { storageMode = .wipe } }
                    }
                }
            }
            Section_("sharing", "Your other devices", "This file is shared through a synced folder. Keys picks up changes from your other computers on its own.", in: on, first: first) { sharing }
        }
        Section_("backup", "Backup", in: on, first: first) {
            SetGroup {
                SetRow("Export", "An encrypted file, or plain JSON or CSV.") { Btn("Export", .outline, .sm, icon: Glyph("FileDown", 14)) { dialog = .export } }
                SetRow("Import", "From Keys, 1Password, Bitwarden, LastPass, KeePass, or a browser.") { Btn("Import", .outline, .sm, icon: Glyph("FileUp", 14)) { dialog = .import } }
                SetRow("Automatic backups", "Encrypted copies on this computer, to go back to.") { Btn("Show", .outline, .sm, label: "Show automatic backups") { dialog = .backups } }
            }
        }
        if let u = app.updates.status { Section_("updates", "Updates", in: on, first: first) { SetGroup { updates(u) } } }
        Section_("categories", "Categories", "Organise items into folders.", in: on, first: first) {
            SetGroup {
                SetRow("Enable categories", "Show folders in the sidebar and item editor.") { Switch("Enable categories", on: s.categoriesEnabled) { vault.patch(["categoriesEnabled": $0]) } }
                SetRow("Manage categories", "\(plural(vault.categories.count, "folder")): rename, recolour, add or delete.") { Btn("Manage", .outline, .sm) { dialog = .categories } }
            }
        }
    }
    private func select(_ label: String, _ desc: String?, _ options: [(value: Double, label: String)], _ value: Double, _ key: String) -> some View {
        SetRow(label, desc) { Select(label, options, value: value, compact: true) { vault.patch([key: $0]) } }
    }

    @ViewBuilder private var sharing: some View {
        SetGroup {
            if let d = vault.sync?.devices, !d.isEmpty {
                ForEach(d, id: \.name) { d in
                    SetRow(d.name, "\(d.platform.isEmpty ? "" : "\(d.platform) · ")open now, last seen \(timeAgo(d.lastSeenAt))", lead: AnyView(Circle().fill(RGBA(0x22c55e).color).frame(width: 7, height: 7).background { Circle().inset(by: -3).fill(RGBA(0x22c55e).alpha(0.2).color) })) { EmptyView() }
                }
            } else { SetRow("No other computer has it open", "When one does, it shows here.") { EmptyView() } }
            ForEach(vault.sync?.conflicts ?? []) { c in
                SetRow("Conflicting copy", "\(c.name): \(plural(c.changes, "change")), saved \(timeAgo(c.modifiedAt))", lead: AnyView(Icon("TriangleAlert", 14, color: pal.warnText))) { Btn("Merge", .outline, .sm, loading: merging == c.path) { merge(c) } }
            }
        }
    }

    private func updates(_ u: UpdateStatus) -> some View {
        let v = u.version ?? ""
        let desc = u.state == "downloading" ? "Downloading Keys \(v)…" : u.state == "ready" ? u.error ?? "Keys \(v) is ready to install." : u.state == "installing" ? "Installing Keys \(v)…" : note.isEmpty ? "You have Keys \(u.current ?? "")." : note
        return SetRow("Updates", desc) {
            if u.state == "ready" { Btn("Install and restart", .primary, .sm) { app.updates.run("install") } } else {
                Btn("Check for updates", .outline, .sm, loading: checking, disabled: u.state == "downloading" || u.state == "installing") {
                    checking = true
                    note = ""
                    Task {
                        do { let n = try await app.updates.act("check"); note = n.state == "none" ? "You’re up to date." : n.state == "error" ? "Couldn’t check: \(n.error ?? "unknown error")" : "" } catch { note = "Couldn’t check for updates." }
                        checking = false
                    }
                }
            }
        }
    }

    // ---- actions

    private func use(_ s: VaultStatus) { status = s; app.updateUnlock(s) }
    private func refresh() { Task { if let s: VaultStatus = try? await Core.get("/status") { use(s) } } }
    private func autoOff() { Task { do { use(try await Core.send("DELETE", "/auto-unlock")) } catch { app.fail(error) } } }
    private func pinOff() {
        Task {
            guard await app.confirm("Turn off PIN unlock?", "You’ll need your master password every time Keys locks.", "Turn off", danger: true) else { return }
            do { try await Core.request("DELETE", "/pin"); app.toast("PIN unlock is off") } catch { app.fail(error) }
            refresh()
        }
    }
    private func removeKit() {
        Task {
            guard await app.confirm("Remove the emergency kit?", "The recovery key you printed stops working.", "Remove kit", danger: true) else { return }
            do { try await Core.request("DELETE", "/recovery-kit"); app.toast("Emergency kit removed") } catch { app.fail(error) }
            refresh()
        }
    }
    private func loadBrowsers() { Task { if let b: [Browser] = try? await Core.get("/browsers") { browsers = b } } }
    private func disconnect(_ b: Browser) {
        Task {
            guard await app.confirm("Disconnect \(b.name)?", "Its extension won’t be able to fill passwords until you connect it again.", "Disconnect", danger: true) else { return }
            do { try await Core.request("DELETE", "/browsers/\(b.id)"); app.toast("Disconnected \(b.name)"); loadBrowsers() } catch { app.fail(error) }
        }
    }
    private func merge(_ c: Conflict) {
        struct Reply: Decodable { var merged: Int, skipped: Int }
        Task {
            guard await app.confirm("Merge this copy?", "\(c.name) has \(plural(c.changes, "change")). Merging applies newer items and permanent deletions from the copy. Keys saves the copy as an archive.", "Merge") else { return }
            merging = c.path
            do {
                let r: Reply = try await Core.send("POST", "/sync/merge", ["path": c.path])
                app.toast("Merged \(plural(r.merged, "change")) from the other copy\(r.skipped > 0 ? ". \(plural(r.skipped, "unreadable item")) left in the copy for review." : "")")
                await vault.merged()
            } catch { app.fail(error) }
            merging = nil
        }
    }

    @ViewBuilder private func show(_ which: Which) -> some View {
        let close = { dialog = nil }
        switch which {
        case .credential: CredentialDialog(credential: credential, close: close, changed: refresh)
        case .kit: RecoveryKitDialog(credential: credential, on: status?.recoveryKit == true, close: close, changed: refresh)
        case .backups: BackupsDialog(credential: credential, close: close) { app.locked() }
        case .touch: TouchIDDialog(credential: credential, close: close)
        case .auto: AutoUnlockDialog(credential: credential, close: close, changed: use)
        case .pin: QuickPinDialog(has: status?.pin != nil, credential: credential, close: close, changed: refresh)
        case .browser: ConnectDialog(close: { dialog = nil; vault.connectBrowser = false }, changed: loadBrowsers)
        case .export: ExportDialog(credential: credential, close: close)
        case .import: ImportDialog(close: close)
        case .categories: CategoriesDialog(close: close)
        }
    }
}

private struct IconChip: View {
    var title: String, on: Bool
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: title, scale: 0.975, radius: 8, ring: false, selected: on, action: action) { s in
            Txt(title, 13, 500, on ? pal.bg : s.hover ? pal.text : pal.text3, lines: 1).frame(maxWidth: .infinity).frame(height: 38)
                .box(on ? pal.text : s.hover ? pal.hover : pal.bg, border: on ? pal.text : s.hover ? pal.borderStrong : pal.border, radius: 8)
                .overlay { if s.focus { RoundedRectangle(cornerRadius: 12, style: .circular).inset(by: -4).strokeBorder(pal.text3.color, lineWidth: 2) } }
                .animation(Motion.ease(0.24), value: on).animation(Motion.ease(0.24), value: s.hover)
        }
    }
}

/// Shortens a long path to its start and its file name, keeping both readable.
func shortPath(_ p: String) -> String {
    var s = p
    if let r = s.range(of: "^/Users/[^/]+", options: .regularExpression) { s.replaceSubrange(r, with: "~") }
    s = s.replacingOccurrences(of: "~/Library/Mobile Documents/com~apple~CloudDocs", with: "iCloud Drive")
    return s.replacingOccurrences(of: "^~/Library/CloudStorage/GoogleDrive-[^/]+/My Drive", with: "Google Drive", options: .regularExpression)
}
/// Long paths break only after a slash, never inside a folder or file name.
private func breakable(_ p: String) -> String { p.split(separator: "/", omittingEmptySubsequences: false).map { $0.map(String.init).joined(separator: "\u{2060}") }.joined(separator: "/\u{200B}") }
func formatSize(_ b: Double?) -> String {
    guard let b else { return "" }
    return b < 1024 ? "\(Int(b)) B" : b < 1024 * 1024 ? "\(Int((b / 1024).rounded())) KB" : String(format: "%.1f MB", b / 1024 / 1024)
}

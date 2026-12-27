import SwiftUI
import UniformTypeIdentifiers

// -------------------------------------------------------------- unlocking

struct CredentialPicker: View {
    var value: CredentialChoice
    var change: (CredentialChoice) -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        let four = value.pinLength == 4, pin = value.type == "pin"
        VStack(spacing: 10) {
            Segmented("Unlock with", [("password", "Password"), ("pin", "PIN"), ("none", "None")], value: value.type, block: true, icons: ["Asterisk", "Hash", "LockOpen"]) { change(CredentialChoice(type: $0, pinLength: value.pinLength)) }
            // Always laid out, so switching kinds never changes the height.
            Segmented("PIN length", [(6, "6 digits"), (4, "4 digits")], value: value.pinLength, small: true) { change(CredentialChoice(type: value.type, pinLength: $0)) }
                .opacity(pin ? 1 : 0).allowsHitTesting(pin).disabled(!pin).accessibilityHidden(!pin)
            FlowText(pieces: [
                .view(AnyView(Badge(text: pin ? (four ? "Weakest" : "Weaker") : value.type == "none" ? "Unprotected" : "Strongest", tone: pin ? (four ? Badge.bad : Badge.warn) : value.type == "none" ? Badge.bad : Badge.good, height: 20, font: 11)), 8),
                .text(pin ? "Easy to crack if someone copies your file." : value.type == "none" ? "Anyone with access to Keys or a copy of this database can open it." : "10 or more characters, any mix."),
            ], size: 12.5, color: pal.text3, center: true, badge: true)
        }
    }
}

struct CredentialDialog: View {
    var credential: Credential
    var close: () -> Void, changed: () -> Void
    @State private var current = ""
    @State private var choice: CredentialChoice
    @State private var next = ""
    @State private var again = ""
    @State private var show = false
    @State private var busy = false
    @State private var error: String?
    @State private var strength = StrengthRater()
    @State private var faded = true
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    init(credential: Credential, close: @escaping () -> Void, changed: @escaping () -> Void) {
        (self.credential, self.close, self.changed) = (credential, close, changed)
        _choice = State(initialValue: CredentialChoice(type: credential.type, pinLength: credential.isPin && credential.length == 4 ? 4 : 6))
    }
    private var ready: Bool {
        let ok = choice.type == "password" ? next.count >= 10 && again == next && (strength.result?.score ?? 0) >= 3 : choice.type == "pin" ? next.count == choice.pinLength && again == next && !weakPin(next, choice.pinLength) : !credential.isNone
        return ok && (credential.isNone || !current.isEmpty)
    }
    private var action: String {
        if choice.type == "none" { return "Remove password or PIN" }
        if choice.type == credential.type, !credential.isPin || credential.length == choice.pinLength { return "Change \(credential.name)" }
        return "Switch to \(choice.type == "pin" ? "a \(choice.pinLength)-digit PIN" : "a master password")"
    }
    var body: some View {
        Dialog("Change unlock method", height: 610, onEnter: submit, onClose: close) {
            VStack(spacing: 16) {
                if !credential.isNone { CredentialField(credential: credential, label: "Current \(credential.name)", value: $current, auto: true, tall: true, submit: submit) }
                Field("Unlock with", center: true) { CredentialPicker(value: choice) { c in choice = c; next = ""; again = ""; error = nil; faded = false; withAnimation(Motion.ease(0.18)) { faded = true } } }.frame(minHeight: 72, alignment: .top)
                Group {
                    if choice.type == "password" {
                        VStack(spacing: 16) {
                            VStack(spacing: 7) {
                                RevealHead(label: "New master password", show: $show, tall: next.isEmpty)
                                Input("New master password", text: Binding { next } set: { next = $0; strength.rate($0) }, secure: !show, onSubmit: submit)
                                if !next.isEmpty { StrengthMeter(result: strength.result) }
                            }.frame(minHeight: 72, alignment: .top)
                            Field("Type it again", center: true, tall: true) { Input("Type it again", text: $again, secure: !show, onSubmit: submit) }
                        }
                    } else if choice.type == "pin" { NewPinFields(id: "cp-pin", length: choice.pinLength, value: $next, again: $again, submit: submit) }
                    // The original keeps an empty row, and its gap, here.
                    else { Color.clear.frame(height: 0) }
                }
                .id("\(choice.type)-\(choice.pinLength)").opacity(faded ? 1 : 0)
                Txt("Keys makes a new vault key. Older copies of your database keep their existing unlock method. An emergency kit you made before stops working.", 12.5, 400, pal.text3, align: .center).frame(maxWidth: .infinity)
                if let error { FormError(error) }
            }
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn(action, .primary, loading: busy, disabled: !ready, action: submit)
        }
    }
    private func submit() {
        struct Reply: Decodable { var credential: Credential }
        guard ready, !busy else { return }
        busy = true
        error = nil
        Task {
            do {
                let r: Reply = try await Core.send("POST", "/account/change-password", ["current": current, "next": next, "type": choice.type])
                await app.credentialChanged(to: next, none: r.credential.isNone)
                changed(); close()
                app.toast(r.credential.isNone ? "Keys now unlocks without a password or PIN" : "Unlock method updated")
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct AutoUnlockDialog: View {
    var credential: Credential
    var close: () -> Void, changed: (VaultStatus) -> Void
    @State private var current = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(AppModel.self) private var app
    var body: some View {
        let name = credential.name
        Dialog("Open without a \(name)?", description: "Anyone using Keys on this computer can reopen it. Copies of the database elsewhere still need your \(name).", width: 420, onEnter: submit, onClose: close) {
            CredentialField(credential: credential, label: "Your \(name)", value: $current, hint: error, auto: true, center: false, submit: submit)
        } foot: {
            Btn("Cancel", .ghost, action: close)
            Btn("Turn on", .primary, loading: busy, disabled: current.isEmpty, action: submit)
        }
    }
    private func submit() {
        guard !current.isEmpty, !busy else { return }
        busy = true
        error = nil
        Task {
            do { changed(try await Core.send("POST", "/auto-unlock", ["current": current])); close(); app.toast("Keys now opens on this computer without asking") } catch { self.error = error.localizedDescription; current = "" }
            busy = false
        }
    }
}

struct TouchIDDialog: View {
    var credential: Credential
    var close: () -> Void
    @State private var current = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(AppModel.self) private var app
    var body: some View {
        let name = credential.name
        Dialog("Unlock with Touch ID?", description: "Any fingerprint added to this Mac can open Keys. Adding or removing one in System Settings turns this off.", width: 420, onEnter: submit, onClose: close) {
            CredentialField(credential: credential, label: "Your \(name)", value: $current, hint: error, auto: true, center: false, submit: submit)
        } foot: {
            Btn("Cancel", .ghost, action: close)
            Btn("Turn on", .primary, loading: busy, disabled: current.isEmpty, action: submit)
        }
    }
    private func submit() {
        guard !current.isEmpty, !busy else { return }
        busy = true
        error = nil
        Task {
            do { try await TouchID.turnOn(current); app.refreshTouch(); close(); app.toast("Touch ID now unlocks Keys") } catch { self.error = error.localizedDescription; current = "" }
            busy = false
        }
    }
}

struct QuickPinDialog: View {
    var has: Bool, credential: Credential
    var close: () -> Void, changed: () -> Void
    @State private var length = 6
    @State private var value = ""
    @State private var again = ""
    @State private var master = ""
    @State private var busy = false
    @State private var error: String?
    @State private var faded = true
    @Environment(AppModel.self) private var app
    private var ready: Bool { value.count == length && again == value && !weakPin(value, length) && !master.isEmpty }
    var body: some View {
        Dialog(has ? "Change unlock PIN" : "Unlock with a PIN", description: "It never encrypts anything on disk. After a restart or 5 wrong tries, your master password is needed again.", onEnter: submit, onClose: close) {
            VStack(spacing: 16) {
                Segmented("PIN length", [(6, "6 digits"), (4, "4 digits")], value: length) { n in length = n; value = ""; again = ""; faded = false; withAnimation(Motion.ease(0.18)) { faded = true } }.frame(maxWidth: .infinity, alignment: .leading)
                NewPinFields(id: "quick-pin", length: length, auto: true, value: $value, again: $again, submit: submit).id(length).opacity(faded ? 1 : 0)
                CredentialField(credential: credential, label: "Your \(credential.name)", value: $master, tall: true, submit: submit)
                if let error { FormError(error) }
            }
            .frame(minHeight: 406, alignment: .top)
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn(has ? "Save PIN" : "Turn on", .primary, loading: busy, disabled: !ready, action: submit)
        }
    }
    private func submit() {
        guard ready, !busy else { return }
        busy = true
        error = nil
        Task {
            do { try await Core.request("POST", "/pin", ["pin": value, "masterPassword": master]); changed(); close(); app.toast("PIN unlock is on") } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// ---------------------------------------------------------------- browsers

struct ConnectDialog: View {
    var close: () -> Void, changed: () -> Void
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        Dialog("Connect a browser", description: "Type the code the Keys extension shows. It changes each time, and works for 3 minutes.", width: 420, onEnter: submit, onClose: close) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    step(1, [.text("In the browser, open "), .code("chrome://extensions"), .text(", turn on Developer mode and choose "), .strong("Load unpacked"), .text(". Pick the unzipped Keys-extension folder, from Keys’ releases on GitHub.")])
                    step(2, [.text("Open the Keys extension and choose "), .strong("Connect to Keys"), .text(".")])
                    step(3, [.text("Type the code it shows here.")])
                }
                Field("Code") {
                    Input("Code", text: Binding { code } set: { code = String($0.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(6)) }, placeholder: "ABC123", mono: true, auto: true, height: 48, font: 20, kern: 4, onSubmit: submit)
                }
                if let error { FormError(error) }
            }
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn("Connect", .primary, loading: busy, disabled: code.count != 6, action: submit)
        }
    }
    private func step(_ n: Int, _ p: [FlowText.Piece]) -> some View {
        HStack(alignment: .top, spacing: 0) { Txt("\(n).", 13.5, 400, pal.text2, lh: 1.5, tabular: true).padding(.trailing, 7).frame(width: 20, alignment: .trailing); FlowText(pieces: p, size: 13.5, color: pal.text2) }
    }
    private func submit() {
        guard code.count == 6, !busy else { return }
        busy = true
        error = nil
        Task {
            do { let b: Browser = try await Core.send("POST", "/browsers/approve", ["code": code]); app.toast("Connected \(b.name)"); close(); changed() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// ------------------------------------------------------------------ backup

@MainActor enum Files {
    /// Tests answer the system panels with these.
    static var saveTo: URL?, openFrom: URL?
    static func save(_ name: String, _ content: String) async throws -> Bool { try await save(name, Data(content.utf8)) }
    static func save(_ name: String, _ content: Data) async throws -> Bool {
        var url = saveTo
        if url == nil {
            let p = NSSavePanel()
            p.nameFieldStringValue = name
            p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            guard let w = FocusCenter.shared.window, await p.beginSheetModal(for: w) == .OK else { return false }
            url = p.url
        }
        guard let url else { return false }
        try content.write(to: url, options: .atomic)
        return true
    }
    static func open(_ types: [UTType] = [.json, .commaSeparatedText]) async -> URL? {
        if let openFrom { return openFrom }
        let p = NSOpenPanel()
        p.allowedContentTypes = types
        p.allowsMultipleSelection = false
        guard let w = FocusCenter.shared.window else { return nil }
        return await p.beginSheetModal(for: w) == .OK ? p.url : nil
    }
}

struct ExportDialog: View {
    var credential: Credential
    var close: () -> Void
    @State private var format = "encrypted"
    @State private var types = EntryType.allCases
    @State private var master = ""
    @State private var password = ""
    @State private var show = false
    @State private var busy = false
    @State private var error: String?
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    private let formats = [("encrypted", "Encrypted", "Locked with a password. Restores into Keys.", "FileLock2"), ("json", "JSON", "Unencrypted, with every field and note.", "FileDown"), ("csv", "CSV", "Unencrypted, for browsers and other apps.", "FileSpreadsheet")]
    private var own: Bool { credential.type != "password" }
    private var ready: Bool { (credential.isNone || !master.isEmpty) && !(own && format == "encrypted" && password.count < 10) }
    var body: some View {
        Dialog("Export a backup", description: "Every export asks for your password or PIN again.", onEnter: submit, onClose: close) {
            VStack(spacing: 16) {
                AutoGrid(min: 0, gap: 8, fixed: 3) { ForEach(Array(formats.enumerated()), id: \.offset) { i, f in card(i, f) } }.accessibilityElement(children: .contain).accessibilityLabel("Export format")
                Field("Include", center: true) { AutoGrid(min: 0, gap: 8, fixed: 2) { ForEach(EntryType.allCases, id: \.self, content: chip) } }
                // Both options share one slot, so switching formats never changes the height.
                ZStack(alignment: .top) {
                    VStack(spacing: 7) {
                        RevealHead(label: "File password", show: $show)
                        Input("File password", text: $password, secure: !show, disabled: format != "encrypted", onSubmit: submit)
                        Txt(own ? "Choose a file password with at least 10 characters." : "Leave blank to use your master password.", 12.5, 400, pal.text3, align: .center)
                    }
                    .opacity(format == "encrypted" ? 1 : 0).allowsHitTesting(format == "encrypted").accessibilityHidden(format != "encrypted")
                    if format != "encrypted" {
                        HStack(spacing: 8) { Icon("TriangleAlert", 15); Txt("Not encrypted: anyone who gets this file can read every password.", 13, 400, pal.warnText, align: .center) }
                            .foregroundStyle(pal.warnText.color).padding(12).frame(maxWidth: .infinity, maxHeight: .infinity).box(pal.warnSoft, radius: 10)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if !credential.isNone { CredentialField(credential: credential, label: "Your \(credential.name)", value: $master, submit: submit) }
                if let error { FormError(error, center: true) }
            }
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn("Export", .primary, icon: Glyph("FileDown"), loading: busy, disabled: !ready, key: "export-go", action: submit)
        }
    }
    private func card(_ i: Int, _ f: (String, String, String, String)) -> some View {
        let on = format == f.0
        return Press(label: f.1, key: "format:\(i)", radius: 12, tabStop: on, selected: on, keys: { k in
            guard let by = ["ArrowDown": 1, "ArrowRight": 1, "ArrowUp": -1, "ArrowLeft": -1][k.key] else { return false }
            let n = (i + by + 3) % 3
            format = formats[n].0
            focusControl("format:\(n)", visible: true)
            return true
        }, action: { format = f.0 }) { s in
            // Cards share the tallest one's height; the spare part is spread over the three rows.
            VStack(alignment: .leading, spacing: 0) {
                TileIcon(Glyph(f.3, 18)).padding(.bottom, 11); Spacer(minLength: 0)
                Txt(f.1, 14, 550).padding(.bottom, 3); Spacer(minLength: 0)
                Txt(f.2, 12.5, 400, pal.text3); Spacer(minLength: 0)
            }
                .padding(15).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .box(s.fill(pal, pal.bg, pal.bg), border: on ? pal.text : s.hover ? pal.borderStrong : pal.border, radius: 12)
                .overlay { if on { RoundedRectangle(cornerRadius: 13, style: .circular).inset(by: -1).strokeBorder(pal.text.color, lineWidth: 1) } }
                .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: on)
        }
        .accessibilityValue(f.2)
    }
    private func chip(_ t: EntryType) -> some View {
        let on = types.contains(t), last = on && types.count == 1
        return Press(label: t.many, disabled: last, radius: 10, selected: on, action: { types = EntryType.allCases.filter { $0 == t ? !on : types.contains($0) } }) { s in
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 5, style: .circular).fill((on ? pal.primary : .clear).color).overlay { RoundedRectangle(cornerRadius: 5, style: .circular).strokeBorder((on ? pal.primary : pal.borderStrong).color, lineWidth: 1.5) }
                    .overlay { if on { Icon("Check", 12, stroke: 3, color: pal.onPrimary) } }.frame(width: 16, height: 16)
                Txt(t.many, 13.5, 500, lines: 1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13).frame(height: 40).box(s.fill(pal, pal.bg, pal.bg), border: on ? pal.text3 : s.hover ? pal.borderStrong : pal.border, radius: 10)
            .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: on)
        }
        .help(last ? "Choose at least one" : "")
    }
    private func submit() {
        struct Reply: Decodable { var filename: String, content: String }
        guard ready, !busy else { return }
        error = nil
        Task {
            if format != "encrypted" { guard await app.confirm("Export without encryption?", "Every password will be readable in the downloaded file. Delete it as soon as you’re done with it.", "Export anyway", danger: true) else { return } }
            busy = true
            do {
                var body: [String: Any] = ["format": format, "masterPassword": master]
                if format == "encrypted", !password.isEmpty { body["exportPassword"] = password }
                if types.count < EntryType.allCases.count { body["types"] = types.map(\.rawValue) }
                let r: Reply = try await Core.send("POST", "/export", body)
                if try await Files.save(r.filename, r.content) { app.toast("Exported \(r.filename)"); close() }
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct ImportDialog: View {
    var close: () -> Void
    @State private var file: URL?
    @State private var size = 0.0
    @State private var locked = false
    @State private var password = ""
    @State private var busy = false
    @State private var over = false
    @State private var error: String?
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        Dialog("Import passwords", description: "A Keys backup, 1Password (.1pux), Bitwarden (.json), KeePass (.kdbx), or a CSV from LastPass or a browser.", onEnter: submit, onClose: close) {
            VStack(spacing: 0) {
                Press(label: file.map { "\($0.lastPathComponent), ready to import" } ?? "Drop a file here, or click to choose one", radius: 16, ring: false, auto: true, action: { Task { if let u = await Files.open([.json, .commaSeparatedText] + ["1pux", "kdbx"].compactMap { UTType(filenameExtension: $0) }) { pick(u) } } }) { s in
                    HStack(spacing: 14) {
                        TileIcon(Glyph("FileUp", 18))
                        Swap(file?.path ?? "") {
                            VStack(alignment: .leading, spacing: 1) {
                                Txt(file?.lastPathComponent ?? "Drop a file here", 14, 550, lines: 1)
                                Txt(file == nil ? "or click to choose one" : String(format: "%.1f KB, ready to import", size / 1024), 13, 400, pal.text3)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(19.5)
                    .background(RoundedRectangle(cornerRadius: 16, style: .circular).fill(s.fill(pal, pal.hover, over ? pal.hover : pal.subtle).color))
                    .overlay { RoundedRectangle(cornerRadius: 16, style: .circular).strokeBorder((s.hover || over || s.focus ? pal.text3 : pal.borderStrong).color, style: StrokeStyle(lineWidth: 1.5, dash: s.focus ? [] : [4.5, 3])) }
                    .animation(Motion.quick, value: s.hover || over)
                }
                .dropDestination(for: URL.self) { urls, _ in if let u = urls.first { pick(u) }; return !urls.isEmpty } isTargeted: { over = $0 }
                Reveal(locked) { Field("File password", center: true) { Input("File password", text: $password, secure: true, auto: true, key: "import-password", onSubmit: submit) }.padding(.top, 16) }
                if let error { FormError(error, center: true).padding(.top, 16) }
            }
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn("Import", .primary, icon: Glyph("FileUp"), loading: busy, disabled: file == nil, key: "import-go", action: submit)
        }
    }
    private func pick(_ u: URL) {
        file = u
        size = Double((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        locked = false
        error = nil
        focusControl("import-go", visible: false)
    }
    private func submit() {
        struct Reply: Decodable { var imported: Int, skipped: Int, source: String, unsupported: Int?, rejected: [String]? }
        guard let file, !busy else { return }
        busy = true
        error = nil
        Task {
            do {
                let data = try await Task.detached { try Data(contentsOf: file) }.value
                var body: [String: Any] = ["1pux", "kdbx"].contains(file.pathExtension.lowercased()) ? ["data": data.base64EncodedString()] : ["content": String(decoding: data, as: UTF8.self)]
                if !password.isEmpty { body["password"] = password }
                let r: Reply = try await Core.send("POST", "/import", body)
                app.toast("Imported \(plural(r.imported, "item")) from \(r.source)" + (r.skipped > 0 ? ", skipped \(r.skipped)" : ""))
                if let n = r.unsupported, n > 0 { app.toast("\(plural(n, "item")) left out: Keys has no place for that kind of item.", error: true) }
                if let names = r.rejected { app.toast("Couldn’t import \(someOf(names)). Something in there is too long or not valid.", error: true) }
                vault.reloadAll()
                close()
            } catch {
                if let c = (error as? APIError)?.code, c == "NEEDS_PASSWORD" || c == "BAD_PASSWORD" { locked = true; DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focusControl("import-password") } }
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

// -------------------------------------------------------------- categories

struct CategoriesDialog: View {
    var close: () -> Void
    @State private var editing: String?
    @State private var adding = false
    @State private var name = ""
    @State private var newName = ""
    @State private var newColor: String?
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        Dialog("Categories", description: "Click a folder to change its colour.", width: 420, onClose: close) {
            FitScroll(max: 358) {
                Lines(color: pal.border) {
                    ForEach(vault.categories) { c in
                        CategoryRow(category: c, editing: editing == c.id, name: $name, edit: { editing = c.id; name = c.name }, cancel: { editing = nil },
                                    save: { Task { if await vault.editCategory(c.id, name: name.trimmingCharacters(in: .whitespaces)) { editing = nil } } },
                                    color: { v in Task { _ = await vault.editCategory(c.id, color: .some(v)) } }, remove: { remove(c) })
                    }
                    if adding {
                        HStack(spacing: 11) {
                            ColorButton(label: "Folder colour", menu: "Folder colour for the new category", color: newColor) { newColor = $0 }
                            CategoryNameField(label: "New category name", placeholder: "New category name", save: "Save category", text: $newName, off: newName.trimmingCharacters(in: .whitespaces).isEmpty, submit: add) { adding = false; newName = "" }
                        }
                        .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14)).frame(minHeight: 50)
                    } else {
                        Press(label: "Add category", radius: 0, action: { adding = true }) { s in
                            HStack(spacing: 10) { Icon("Plus", 15); Txt("Add category", 13.5, 500, s.hover ? pal.text : pal.text3) }.foregroundStyle((s.hover ? pal.text : pal.text3).color)
                                .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).background(s.fill(pal, pal.subtle).color).animation(Motion.quick, value: s.hover)
                        }
                    }
                }
            }
            .animation(Motion.reveal, value: vault.categories.map(\.id))
            .padding(1).clipShape(RoundedRectangle(cornerRadius: 10, style: .circular)).box(pal.bg, border: pal.border, radius: 10)
            .padding(EdgeInsets(top: -4, leading: -4, bottom: 0, trailing: -4))
        } foot: { EmptyView() }
    }
    private func add() {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        Task { if await vault.addCategory(n, newColor) { newName = ""; newColor = nil; adding = false } }
    }
    private func remove(_ c: Category) {
        Task {
            guard await app.confirm("Delete the \(c.name) category?", "Items in it are kept and become uncategorised.", "Delete category", danger: true) else { return }
            do { try await Core.request("DELETE", "/categories/\(c.id)") } catch { app.fail(error) }
            await vault.loadCategories()
            await vault.loadEntries()
        }
    }
}
private struct CategoryRow: View {
    var category: Category, editing: Bool
    @Binding var name: String
    var edit: () -> Void, cancel: () -> Void, save: () -> Void, color: (String?) -> Void, remove: () -> Void
    @State private var hover = false
    @State private var within = FocusWithin()
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 11) {
            ColorButton(label: "Folder colour for \(category.name)", menu: "Folder colour for \(category.name)", color: category.color, change: color)
            if editing { CategoryNameField(label: "Category name", placeholder: "", save: "Save name", text: $name, off: false, submit: save, cancel: cancel) } else {
                Txt(category.name, 14, 500, lines: 1).frame(maxWidth: .infinity, alignment: .leading)
                IconBtn("Delete \(category.name)", Glyph("Trash2", 15), action: remove).opacity(hover || within.count > 0 && FocusCenter.shared.keyboard ? 1 : 0).animation(Motion.quick, value: hover)
                IconBtn("Rename \(category.name)", Glyph("Pencil", 15), action: edit)
            }
        }
        .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14)).frame(minHeight: 50).contentShape(Rectangle()).hover($hover)
        .environment(\.focusWithin, within)
    }
}
private struct ColorButton: View {
    var label: String, menu: String, color: String?
    var change: (String?) -> Void
    @State private var open = false
    var body: some View {
        Press(label: label, tip: Tip(text: label), scale: 0.94, radius: 8, expanded: open, onDown: true, action: { open.toggle() }) { s in FolderIcon(color: color).frame(width: 32, height: 32).modifier(HoverFill(on: s.hover)) }
            .layer(open) { r in Placement(anchor: r, align: .start) { ColorPopover(label: menu, value: color, anchor: r, change: change) { open = false } } }
            .padding(EdgeInsets(top: -4, leading: -6, bottom: -4, trailing: 0))
    }
}
private struct HoverFill: ViewModifier {
    var on: Bool
    @Environment(\.pal) private var pal
    func body(content: Content) -> some View { content.foregroundStyle((on ? pal.text : pal.text3).color).box(on ? pal.hover : .clear, radius: 8) }
}
private struct CategoryNameField: View {
    var label: String, placeholder: String, save: String
    @Binding var text: String
    var off: Bool
    var submit: () -> Void, cancel: () -> Void
    var body: some View {
        HStack(spacing: 4) {
            Input(label, text: Binding { text } set: { text = String($0.prefix(60)) }, placeholder: placeholder, size: .sm, auto: true, key: "manage-category", onSubmit: submit)
            IconBtn(save, Glyph("Check"), disabled: off, action: submit)
            IconBtn("Cancel", Glyph("X"), action: cancel)
        }
        .onKeys { k in if k.key == "Escape" { cancel(); return true }; return false }
        .onAppear { DispatchQueue.main.async { focusControl("manage-category") } }
    }
}

import AppKit
import SwiftUI

/// Settings: make a recovery key and print it (RecoveryKit.tsx).
struct RecoveryKitDialog: View {
    var credential: Credential, on: Bool
    var close: () -> Void, changed: () -> Void
    @State private var current = ""
    @State private var kit: RecoveryKit?
    @State private var busy = false
    @State private var error: String?
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        Dialog(kit != nil ? "Your recovery key" : "Emergency kit",
               description: kit != nil ? "Print it or write it down now. Keys doesn’t keep it, so it can’t be shown again."
                   : "Keys makes a recovery key for you to print.\(on ? " Your earlier kit stops working." : "") Anyone with it and your database can open your vault.",
               width: 420, onEnter: kit == nil ? submit : nil, onClose: leave) {
            VStack(spacing: 16) {
                if let kit {
                    HStack(spacing: 8) {
                        Txt(twoLines(kit.recoveryKey), 15, 400, lh: 1.7, ls: 0.03, mono: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        CopyBtn("Copy recovery key") { await app.copy(kit.recoveryKey, "recovery key") }
                    }
                    .padding(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 10)).box(pal.subtle, border: pal.border, radius: 12)
                } else {
                    CredentialField(credential: credential, label: "Your \(credential.name)", value: $current, auto: true, center: false, submit: submit)
                }
                if let error { FormError(error, center: true) }
            }
        } foot: {
            Btn(kit != nil ? "Done" : "Cancel", .outline, action: leave)
            if let kit { Btn("Print", .primary, icon: Glyph("Printer", 15)) { KitSheet.print(kit, pin: credential.isPin) } } else { Btn("Create kit", .primary, loading: busy, disabled: current.isEmpty, action: submit) }
        }
    }
    /// Four groups on each line. The line break is ignored when the key is typed or pasted back.
    private func twoLines(_ key: String) -> String { String(key.prefix(20)) + "\n" + key.dropFirst(20) }
    /// Not while the key is being made: it's shown once, and the earlier one has already stopped working.
    private func leave() { if !busy { close() } }
    private func submit() {
        guard !current.isEmpty, !busy else { return }
        busy = true
        error = nil
        Task {
            do { kit = try await Core.send("POST", "/recovery-kit", ["current": current]); changed() } catch { self.error = error.localizedDescription }
            current = ""
            busy = false
        }
    }
}

/// The sheet of paper.
@MainActor enum KitSheet {
    static func view(_ kit: RecoveryKit, pin: Bool, width: CGFloat) -> NSTextView {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ size: CGFloat = 12, bold: Bool = false, mono: Bool = false, before: CGFloat = 0, after: CGFloat = 4) {
            let p = NSMutableParagraphStyle()
            p.lineHeightMultiple = 1.25; p.paragraphSpacingBefore = before; p.paragraphSpacing = after
            let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .medium) : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
            out.append(NSAttributedString(string: s + "\n", attributes: [.font: font, .paragraphStyle: p, .foregroundColor: NSColor.black]))
        }
        add("Keys emergency kit", 22, bold: true, after: 12)
        add("This recovery key opens your vault if you forget your password or PIN. Keep this page somewhere safe, away from your computer.")
        add("Recovery key", bold: true, before: 18)
        add(kit.recoveryKey, 16, mono: true, before: 6, after: 6)
        add("Your database", bold: true, before: 18)
        add(kit.path)
        add("To use it", bold: true, before: 18)
        add("1. Open Keys and choose “Forgot your \(pin ? "PIN" : "password")?” on the lock screen.")
        add("2. Type the recovery key above.")
        add("3. Choose a new master password, then make a new kit: this key works once.")
        add("Made \(formatDate(kit.createdAt)). Anyone with this page and your database can open your vault. Changing your password or PIN ends this kit.", before: 18)
        let v = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        v.appearance = NSAppearance(named: .aqua)
        v.backgroundColor = .white
        v.textStorage?.setAttributedString(out)
        v.sizeToFit()
        return v
    }
    static func print(_ kit: RecoveryKit, pin: Bool) {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        (info.leftMargin, info.rightMargin, info.topMargin, info.bottomMargin) = (54, 54, 54, 54)
        info.isVerticallyCentered = false
        info.horizontalPagination = .fit
        let job = NSPrintOperation(view: view(kit, pin: pin, width: info.paperSize.width - 108), printInfo: info)
        job.jobTitle = "Keys emergency kit"
        if let w = FocusCenter.shared.window { job.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil) } else { job.run() }
    }
}

/// Lock screen: open with the kit's key and choose a new master password.
struct RecoveryDialog: View {
    var close: () -> Void
    var recovered: (VaultStatus) -> Void
    @State private var key = ""
    @State private var next = ""
    @State private var again = ""
    @State private var show = false
    @State private var busy = false
    @State private var error: String?
    @State private var strength = StrengthRater()
    private var ready: Bool { key.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.count == 32 && next.count >= 10 && again == next && (strength.result?.score ?? 0) >= 3 }
    var body: some View {
        Dialog("Use your emergency kit", description: "Type the recovery key from your kit, then choose a new master password.", width: 420, onEnter: submit, onClose: close) {
            VStack(spacing: 16) {
                Field("Recovery key", center: true) { Input("Recovery key", text: $key, mono: true, auto: true, onSubmit: submit) }
                VStack(spacing: 7) {
                    RevealHead(label: "New master password", show: $show)
                    Input("New master password", text: $next, secure: !show, onSubmit: submit)
                    if !next.isEmpty { StrengthMeter(result: strength.result) }
                }
                Field("Type it again", hint: "At least 10 characters, rated Strong or better.", center: true) { Input("Type it again", text: $again, secure: !show, onSubmit: submit) }
                if let error { FormError(error, center: true) }
            }
        } foot: {
            Btn("Cancel", .outline, action: close)
            Btn("Open vault", .primary, loading: busy, disabled: !ready, action: submit)
        }
        .onChange(of: next) { _, v in strength.rate(v) }
    }
    private func submit() {
        guard ready, !busy else { return }
        busy = true
        error = nil
        Task {
            do { recovered(try await Core.send("POST", "/unlock/recovery", ["recoveryKey": key, "next": next, "type": "password"])) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

/// The copies Keys made by itself: go back to one, or make one now (BackupsDialog.tsx).
struct BackupsDialog: View {
    /// Nil when the database can't be opened, so there's nothing to confirm with.
    var credential: Credential?
    var close: () -> Void, restored: () -> Void
    @State private var list: [AutoBackup]?
    @State private var chosen: AutoBackup?
    @State private var current = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\.pal) private var pal
    private var asks: Bool { credential.map { !$0.isNone } ?? false }
    private func when(_ t: Double) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM jmm")
        return f.string(from: Date(timeIntervalSince1970: t / 1000))
    }
    var body: some View {
        Dialog(chosen != nil ? "Restore this backup?" : "Automatic backups",
               description: chosen.map { "Your items go back to how they were on \(when($0.createdAt)). Keys locks, and opens with the password or PIN it had then.\(credential != nil ? " What you have now is backed up first." : "")" }
                   ?? "Encrypted copies kept on this computer. Keys makes one a day when something changed, and keeps the last 7.",
               width: 420, onEnter: chosen != nil ? restore : nil, onClose: close) {
            VStack(spacing: 16) {
                if chosen != nil {
                    if asks, let credential { CredentialField(credential: credential, label: "Your \(credential.name)", value: $current, auto: true, center: false, submit: restore) }
                } else if let list {
                    if list.isEmpty { Txt("No backups yet.", 12.5, 400, pal.text3) } else {
                        SetGroup { ForEach(list) { b in SetRow(when(b.createdAt), "\(timeAgo(b.createdAt)) · \(formatSize(b.size))") { Btn("Restore", .outline, .sm, label: "Restore \(when(b.createdAt))") { chosen = b; error = nil } } } }
                    }
                } else if error == nil { Spinner().foregroundStyle(pal.text.color) }
                if let error { FormError(error, center: true) }
            }
        } foot: {
            if chosen != nil {
                Btn("Back", .outline, icon: Glyph("ArrowLeft", 15)) { chosen = nil; current = ""; error = nil }
                Btn("Restore", .primary, loading: busy, disabled: asks && current.isEmpty, action: restore)
            } else {
                Btn("Close", .outline, action: close)
                if credential != nil { Btn("Back up now", .primary, icon: Glyph("HardDriveDownload", 15), loading: busy, action: now) }
            }
        }
        .task { run { list = try await Core.get("/backups") } }
    }
    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task { do { try await work() } catch { self.error = error.localizedDescription }; busy = false }
    }
    private func now() { run { list = try await Core.send("POST", "/backups"); AppModel.shared.toast("Backup saved") } }
    private func restore() {
        guard let chosen, !busy, !asks || !current.isEmpty else { return }
        run {
            try await Core.request("POST", "/backups/restore", asks ? ["name": chosen.name, "current": current] : ["name": chosen.name])
            restored()
        }
    }
}

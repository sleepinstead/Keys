import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum StorageMode: String { case connect, create, move, wipe
    var title: String { switch self { case .connect: "Connect a database"; case .create: "New database"; case .move: "Move your database"; case .wipe: "Erase this database?" } }
    var about: String { switch self {
    case .connect: "Open an existing Keys database file. Keys will lock and use that file from now on."
    case .create: "Create an empty database in a folder you choose, then choose how it unlocks."
    case .move: "Copy everything to a new file and keep working from there. The old file stays where it is."
    case .wipe: "Every item, category and setting in this file is permanently deleted, and Keys returns to setup. This can’t be undone." } }
    var action: String { switch self { case .connect: "Connect"; case .create: "Create"; case .move: "Move"; case .wipe: "Erase everything" } }
}

/// The system's own file panels, where the original asks for a path.
@MainActor func pickDatabase(save: Bool) async -> String? {
    let panel: NSSavePanel = save ? NSSavePanel() : NSOpenPanel()
    panel.message = save ? "Save the Keys database as" : "Choose your Keys database"
    if save { panel.nameFieldStringValue = "Keys.sqlite" } else if let open = panel as? NSOpenPanel { open.canChooseDirectories = false; open.allowsMultipleSelection = false }
    guard let window = FocusCenter.shared.window else { return nil }
    return await panel.beginSheetModal(for: window) == .OK ? panel.url?.path : nil
}

/// Pick a database location, then connect, create, move or erase.
struct StorageDialog: View {
    var mode: StorageMode
    var storage: StorageInfo
    /// The current database's credential, or nil for one that is still being set up.
    var credential: Credential?
    var onClose: () -> Void
    var onDone: (VaultStatus) -> Void
    @State private var path = ""
    @State private var current = ""
    @State private var busy = false
    @State private var browsing = false
    @State private var error: String?

    private var needsPath: Bool { mode != .wipe }
    private var requires: Bool { credential.map { !$0.isNone } ?? false }
    private var ready: Bool {
        if needsPath, path.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        guard requires, let credential else { return true }
        return credential.isPin ? current.count == credential.length : !current.isEmpty
    }

    var body: some View {
        Dialog(mode.title, description: mode.about, width: 420, onClose: onClose) {
            VStack(spacing: 16) {
                if needsPath {
                    Field(mode == .connect ? "Database file" : "Save as",
                          hint: (storage.canBrowse ? "Browse, or paste the full location." : "Paste the full location, like ~/Documents/Keys.sqlite.") + " \(cloudFolders.replacingOccurrences(of: ", ", with: " and ")) work when the file is kept on this device.", center: true) {
                        HStack(spacing: 8) {
                            Input(mode == .connect ? "Database file" : "Save as", text: $path, placeholder: "~/Library/Mobile Documents/com~apple~CloudDocs/Keys.sqlite", mono: true, auto: true, font: 12.5, onSubmit: submit)
                            if storage.canBrowse {
                                Btn("Browse", .outline, icon: Glyph("FolderOpen", 15), loading: browsing) {
                                    Task { browsing = true; error = nil; if let p = await pickDatabase(save: mode != .connect) { path = p }; browsing = false }
                                }
                            }
                        }
                    }
                }
                if requires, let credential {
                    Field("Current \(credential.name)", center: true) {
                        if credential.isPin {
                            DigitField("Current \(credential.length ?? 6)-digit PIN", length: credential.length ?? 6, value: $current, auto: !needsPath, small: true, onSubmit: submit)
                        } else {
                            Input("Current \(credential.name)", text: $current, secure: true, auto: !needsPath, onSubmit: submit)
                        }
                    }
                }
                if let error { FormError(error, center: true) }
            }
        } foot: {
            Btn("Cancel", .outline, action: onClose)
            Btn(mode.action, mode == .wipe ? .danger : .primary, loading: busy, disabled: !ready, action: submit)
        }
    }

    private func submit() {
        guard ready, !busy else { return }
        busy = true
        error = nil
        Task {
            do {
                var body: [String: Any] = needsPath ? ["path": path] : [:]
                if requires { body["current"] = current }
                onDone(try await Core.send("POST", "/storage/\(mode.rawValue)", body))
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

/// The card for a database that can't be opened, and for the app's own failures.
struct TroubleCard<Actions: View>: View {
    var icon: String, title: String, message: String, detail: String?
    @ViewBuilder var actions: Actions
    @Environment(\.pal) private var pal
    var body: some View {
        LockPage { z in
            VStack(spacing: 0) {
                Icon(icon, 22 * z).foregroundStyle(pal.danger.color).frame(width: 52 * z, height: 52 * z).box(pal.danger.alpha(0.12), radius: 16 * z).padding(.bottom, 16 * z)
                Txt(title, 24 * z, 650, lh: 1.2, ls: -0.025, align: .center).accessibilityAddTraits(.isHeader)
                Txt(message, 14.5 * z, 400, pal.text3, lh: 1.5, align: .center).frame(maxWidth: Lede.width(z)).padding(.top, 6 * z)
                if let detail {
                    Txt(detail.map(String.init).joined(separator: "\u{200B}"), 12 * z, 400, lh: 1.5, mono: true).accessibilityLabel(detail).help(detail).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12 * z).padding(.vertical, 10 * z).box(pal.subtle, radius: 10 * z).padding(.top, 14 * z)
                }
                VStack(spacing: 8 * z) { actions }.padding(.top, 18 * z)
            }
        }
    }
}
enum Lede {
    /// `max-width: 32ch`: 32 widths of "0".
    static func width(_ z: CGFloat) -> CGFloat { 32 * ("0" as NSString).size(withAttributes: [.font: Type.ns(14.5 * z)]).width }
}

struct StorageUnavailable: View {
    var storage: StorageInfo
    var onChanged: () -> Void
    @State private var mode: StorageMode?
    @State private var backups = false
    @State private var busy = ""
    @State private var error: String?
    var body: some View {
        let z: CGFloat = 1.15
        TroubleCard(icon: "DatabaseZap", title: "Can’t open your database", message: error ?? storage.error ?? "", detail: storage.path) {
            Btn("Try again", .primary, loading: busy == "retry", block: true, radius: 10 * z, height: 36 * z, padding: 14 * z, font: 14 * z) { run("retry") }
            Btn("Choose another file", .outline, block: true, radius: 10 * z, height: 36 * z, padding: 14 * z, font: 14 * z) { mode = .connect }
            Btn("Restore a backup", .outline, block: true, radius: 10 * z, height: 36 * z, padding: 14 * z, font: 14 * z) { backups = true }
            TextBtn("Use the built-in database instead", size: 13 * z, disabled: !busy.isEmpty) { run("default") }.padding(.top, 8 * z)
        }
        .layer(backups) { _ in BackupsDialog(credential: nil, close: { backups = false }) { backups = false; onChanged() } }
        .layer(mode != nil) { _ in
            Held(mode) { StorageDialog(mode: $0, storage: storage, credential: nil, onClose: { mode = nil }, onDone: { _ in onChanged() }) }
        }
    }
    private func run(_ which: String) {
        busy = which
        error = nil
        Task {
            do { try await Core.request("POST", "/storage/\(which)", which == "default" ? [String: Any]() : nil); onChanged() } catch { self.error = error.localizedDescription }
            busy = ""
        }
    }
}

/// Keeps showing the last value while a dialog closes and its state is already nil.
struct Held<T, Content: View>: View {
    var value: T?
    @ViewBuilder var content: (T) -> Content
    @State private var last: T?
    init(_ value: T?, @ViewBuilder content: @escaping (T) -> Content) { (self.value, self.content) = (value, content); _last = State(initialValue: value) }
    var body: some View { if let v = value ?? last { content(v).onAppear { last = v } } }
}

/// Full-page message when the interface can't start.
struct ErrorScreen: View {
    var detail: String
    var action: () -> Void
    var body: some View {
        let z: CGFloat = 1.15
        TroubleCard(icon: "TriangleAlert", title: "Something went wrong", message: "Keys ran into a problem showing this page. Reloading usually fixes it.", detail: detail) {
            Btn("Reload Keys", .primary, block: true, radius: 10 * z, height: 36 * z, padding: 14 * z, font: 14 * z, action: action)
        }
    }
}

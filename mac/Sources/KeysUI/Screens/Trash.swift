import SwiftUI

struct TrashPage: View {
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var items: [EntrySummary]?
    @State private var slow = false
    @State private var purging: [EntrySummary]?
    @State private var everything = false
    @State private var busy = false
    @State private var error: String?
    @State private var menuAt: CGPoint?
    @State private var target: EntrySummary?
    @Environment(\.pal) private var pal

    private var credential: Credential { app.status?.credential ?? Credential(type: "password") }

    var body: some View {
        ZStack {
            if let items { page(items) } else if let error { FormError(error, center: true) } else if slow { Spinner(size: 20).foregroundStyle(pal.text.color) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .task { try? await Task.sleep(for: .milliseconds(300)); slow = true }
        .contextMenu(at: $menuAt, target.map { "Actions for \($0.title)" } ?? "Actions") {
            guard let t = target else { return [] }
            return [MenuItem("Restore", icon: Glyph("RotateCcw", 15)) { restore([t]) }, MenuItem("Delete permanently…", icon: Glyph("Trash2", 15), danger: true, separator: true) { everything = false; purging = [t] }]
        }
        .layer(purging != nil) { _ in
            Held(purging) { list in
                PurgeDialog(items: list, all: everything, credential: credential, close: { purging = nil }) { n in
                    purging = nil
                    app.toast("Deleted \(plural(n, "item")) permanently")
                    Task { await load() }
                    vault.reloadAll()
                }
            }
        }
    }

    private func load() async { do { items = try await Core.get("/trash") } catch { self.error = error.localizedDescription } }
    private func restore(_ list: [EntrySummary]) {
        busy = true
        Task {
            do {
                try await Core.request("POST", "/trash/restore", ["ids": list.map(\.id)])
                app.toast(list.count == 1 ? "Restored \(list[0].title)" : "Restored \(plural(list.count, "item"))")
                await load()
                vault.reloadAll()
            } catch { app.fail(error) }
            busy = false
        }
    }

    private func page(_ items: [EntrySummary]) -> some View {
        PageView(title: "Recently deleted", lede: "Deleted items wait here until you remove them for good.") {
            if !items.isEmpty {
                HStack(spacing: 6) {
                    Btn("Restore all", .outline, .sm, icon: Glyph("RotateCcw", 14), disabled: busy) { restore(items) }
                    Btn("Empty", .danger, .sm, icon: Glyph("Trash2", 14), disabled: busy) { everything = true; purging = items }
                }
            }
        } content: { w in
            if w > sideBySide { MainSide(side: 340, gap: 16, top: 24) { list(items) } aside: { side(items) } } else { VStack(spacing: items.isEmpty ? 16 : 0) { list(items); side(items) } }
        }
    }

    @ViewBuilder private func list(_ items: [EntrySummary]) -> some View {
        if items.isEmpty {
            EmptyState(title: "Nothing in Recently deleted") { Note("When you delete an item it comes here first, so you can restore it if you change your mind.") }
        } else {
            Group_ {
                ForEach(items) { i in
                    HStack(spacing: 12) {
                        if !vault.settings.hideIcons[i.type] { Monogram(title: i.title, icon: i.icon) }
                        VStack(alignment: .leading, spacing: 0) {
                            Txt(i.title, 14, 550, lines: 1)
                            Txt("\(i.username.isEmpty ? "" : "\(i.username), ")deleted \(timeAgo(i.deletedAt ?? 0))", 12.5, 400, pal.text3, lines: 1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Btn("Restore", .outline, .sm, disabled: busy, label: "Restore \(i.title)") { restore([i]) }
                        IconBtn("Delete \(i.title) permanently", Glyph("Trash2"), danger: true, disabled: busy) { everything = false; purging = [i] }
                    }
                    .padding(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 10))
                    .background((menuAt != nil && target?.id == i.id ? pal.hover : .clear).color)
                    .onRightClick { if !busy { target = i; menuAt = $0 } }
                }
            }
        }
    }

    private func side(_ items: [EntrySummary]) -> some View {
        VStack(spacing: 14) {
            if !items.isEmpty { summary(items) }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    SideTitle("How it works")
                    Guide(items: [("Delete", "Deleting an item moves it here. It disappears from your lists, the audit and exports."), ("Restore", "Puts the item back exactly as it was, password history included."),
                                  ("Delete permanently", "Erases it from your database file for good.\(credential.isNone ? "" : " Keys asks for your \(credential.name) first.")")])
                }
            }
        }
    }

    /// What's in the bin at a glance: how much, of what kind, and how long it has been there.
    private func summary(_ items: [EntrySummary]) -> some View {
        let kinds = EntryType.allCases.map { t in (t, items.filter { $0.type == t }.count) }.filter { $0.1 > 0 }
        let tone: [EntryType: RGBA] = [.login: RGBA(0x3b82f6), .note: RGBA(0xf59e0b), .apiKey: RGBA(0x8b5cf6), .recovery: RGBA(0x14b8a6)]
        let week = items.filter { nowMs() - ($0.deletedAt ?? 0) < 7 * 86_400_000 }.count
        return Card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 10) { Txt("\(items.count)", 34, 650, lh: 1, ls: -0.03, tabular: true); Txt(items.count == 1 ? "item can be restored" : "items can be restored", 13, 400, pal.text3) }.frame(height: 34)
                Shares(shares: kinds.map { CGFloat($0.1) }) { ForEach(kinds, id: \.0) { Capsule(style: .circular).fill(tone[$0.0]!.color) } }.frame(height: 8).accessibilityHidden(true)
                VStack(spacing: 8) {
                    ForEach(kinds, id: \.0) { t, n in
                        HStack(spacing: 8) { Circle().fill(tone[t]!.color).frame(width: 8, height: 8); Txt(n == 1 ? t.one : t.many, 13, 400, pal.text2); Spacer(minLength: 0); Txt("\(n)", 13, 600, tabular: true) }.accessibilityElement(children: .combine)
                    }
                }
                VStack(spacing: 8) {
                    time("Last deleted", timeAgo(items[0].deletedAt ?? 0))
                    if items.count > 1 { time("Oldest here", timeAgo(items.last!.deletedAt ?? 0)) }
                    time("This week", plural(week, "item"))
                }
                .padding(.top, 15).lineAbove(pal.border)
                Txt("Nothing here is erased on its own. Items stay until you restore them or delete them permanently.", 12.5, 400, pal.text3, lh: 1.5)
            }
        }
    }
    private func time(_ a: String, _ b: String) -> some View { HStack(spacing: 12) { Txt(a, 13, 400, pal.text3); Spacer(minLength: 0); Txt(b, 13, 500, align: .trailing) }.accessibilityElement(children: .combine) }
}

/// Asks for the vault's password or PIN before deleting items for good.
private struct PurgeDialog: View {
    var items: [EntrySummary], all: Bool, credential: Credential
    var close: () -> Void
    var done: (Int) -> Void
    @State private var secret = ""
    @State private var busy = false
    @State private var error: String?
    private var ready: Bool { credential.isNone || (credential.isPin ? secret.count == credential.length : !secret.isEmpty) }
    var body: some View {
        let name = credential.name
        Dialog(all ? "Empty Recently deleted?" : items.count == 1 ? "Delete \(items[0].title) permanently?" : "Delete \(plural(items.count, "item")) permanently?",
               description: credential.isNone ? "This can’t be undone." : "This can’t be undone. Enter your \(name) to confirm.", width: 420, onEnter: purge, onClose: close) {
            VStack(spacing: 16) {
                if credential.isPin {
                    DigitField("Your \(credential.length ?? 6)-digit PIN", length: credential.length ?? 6, value: $secret, disabled: busy, auto: true, small: true, onSubmit: purge)
                } else if !credential.isNone {
                    Field(name.prefix(1).uppercased() + name.dropFirst(), center: true) { Input(name, text: $secret, secure: true, disabled: busy, auto: true, onSubmit: purge) }
                }
                if let error { FormError(error, center: true) }
            }
            .frame(maxWidth: .infinity)
        } foot: {
            Btn("Cancel", action: close)
            Btn("Delete permanently", .danger, loading: busy, disabled: !ready, action: purge)
        }
    }
    private func purge() {
        guard ready, !busy else { return }
        struct Reply: Decodable { var purged: Int }
        busy = true
        error = nil
        Task {
            do { let r: Reply = try await Core.send("POST", "/trash/purge", all ? ["all": true, "current": secret] : ["ids": items.map(\.id), "current": secret] as [String: Any]); done(r.purged) } catch { self.error = error.localizedDescription; secret = "" }
            busy = false
        }
    }
}

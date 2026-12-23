import SwiftUI

struct CommandPalette: View {
    @Environment(VaultModel.self) private var vault
    @State private var query = ""
    @State private var at = 0
    @State private var rows = RowBox()
    @Environment(\.pal) private var pal

    private struct Result: Identifiable { var id: String, item: Bool, label: String, sub: String? = nil, icon: AnyView?, run: () -> Void }

    private func score(_ hay: String, _ q: String) -> Int {
        let h = hay.lowercased()
        if h.hasPrefix(q) { return 3 }
        if h.split(whereSeparator: { $0.isWhitespace || ".@_-".contains($0) }).contains(where: { $0.hasPrefix(q) }) { return 2 }
        return h.contains(q) ? 1 : 0
    }
    private var results: [Result] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let commands = EntryType.allCases.map { t in Result(id: "new-\(t)", item: false, label: "New \(t.inline)", icon: AnyView(Icon(t.icon.name, 16))) { vault.openEditor(nil, type: t) } } + [
            Result(id: "gen", item: false, label: "Generate a password", icon: AnyView(Icon("Sparkles", 16))) { vault.select(.generator) },
            Result(id: "audit", item: false, label: "Run security audit", icon: AnyView(Icon("ShieldCheck", 16))) { vault.select(.audit) },
            Result(id: "settings", item: false, label: "Open settings", icon: AnyView(Icon("SlidersHorizontal", 16))) { vault.openSettings() },
            Result(id: "lock", item: false, label: "Lock now", icon: AnyView(Icon("Lock", 16))) { vault.app.lock() },
        ]
        var scored: [(e: EntrySummary, s: Int)] = []
        for e in vault.entries ?? [] {
            let points = q.isEmpty ? 1 : max(score(e.title, q) * 2, score(e.username, q), score(hostname(e.url), q))
            if points > 0 { scored.append((e, points)) }
        }
        scored.sort { a, b in
            if a.s != b.s { return a.s > b.s }
            if !q.isEmpty, a.e.title.count != b.e.title.count { return a.e.title.count < b.e.title.count }
            return a.e.updatedAt > b.e.updatedAt
        }
        let hits = scored.prefix(q.isEmpty ? 5 : 8)
        let items = hits.map { h in
            let e = h.e, host = hostname(e.url)
            return Result(id: e.id, item: true, label: e.title, sub: !e.username.isEmpty ? e.username : !host.isEmpty ? host : e.type.one, icon: vault.settings.hideIcons[e.type] ? nil : AnyView(Monogram(title: e.title, icon: e.icon, size: .sm))) { vault.openItem(e.id) }
        }
        return items + (q.isEmpty ? commands : commands.filter { score($0.label, q) > 0 })
    }

    var body: some View {
        let list = results, on = min(at, max(0, list.count - 1))
        DialogLayer(place: .palette, width: 600, label: "Search and commands", onClose: close) {
            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    Icon("Search", 17).foregroundStyle(pal.text3.color)
                    Input("Search items and commands", text: Binding { query } set: { query = $0; at = 0 }, placeholder: "Search items or type a command", auto: true, bare: true, height: 52, font: 15.5) { pick(list, on) }
                    Press(label: "Close search", radius: 6, closes: true, action: close) { _ in Kbd("Esc") }
                }
                .padding(.leading, 16).padding(.trailing, 14).frame(height: 53).padding(.bottom, 1).lineBelow(pal.border)
                // The web list's "no matches" line keeps its padding while it's empty.
                ZStack { if list.isEmpty { Txt("No items or commands match “\(query)”.", 14, 400, pal.text3, align: .center) } }.padding(.horizontal, 16).padding(.vertical, 28).frame(maxWidth: .infinity)
                ScrollViewReader { scroll in
                    FitScroll {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { i, r in
                                if i == 0 || list[i - 1].item != r.item { Txt(r.item ? (query.isEmpty ? "Recent" : "Items") : "Actions", 12, 500, pal.text4).padding(EdgeInsets(top: 10, leading: 10, bottom: 4, trailing: 10)) }
                                row(i, r, i == on)
                            }
                        }.padding(6)
                    }
                    .onChange(of: at) { _, _ in if FocusCenter.shared.keyboard, list.indices.contains(on) { scroll.scrollTo(list[on].id) } }
                }
                HStack(spacing: 16) {
                    HStack(spacing: 4) { Kbd("↑"); Kbd("↓"); Txt("to move", 12, 400, pal.text4) }
                    HStack(spacing: 4) { Kbd("↵"); Txt("to open", 12, 400, pal.text4) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 9).background(pal.subtle.color).lineAbove(pal.border)
            }
        }
        .picksRows(rows, over: { if let i = $0 { at = i } }) { pick(list, $0) }
        .onKeys { k in
            guard vault.paletteOpen, !k.cmd, !list.isEmpty else { return false }
            switch k.key {
            case "ArrowDown": at = (on + 1) % list.count
            case "ArrowUp": at = (on - 1 + list.count) % list.count
            default: return false
            }
            return true
        }
    }
    private func row(_ i: Int, _ r: Result, _ on: Bool) -> some View {
        HStack(spacing: 11) {
            if let icon = r.icon { icon.foregroundStyle(pal.text3.color).frame(width: 28) }
            HStack(alignment: .firstTextBaseline, spacing: 10) { Txt(r.label, 14, 500, lines: 1).layoutPriority(1); if let s = r.sub { Txt(s, 13, 400, pal.text3, lines: 1) } }.frame(maxWidth: .infinity, alignment: .leading)
            Icon("CornerDownLeft", 15).foregroundStyle(pal.text3.color).opacity(on ? 1 : 0)
        }
        .padding(.horizontal, 10).frame(height: 42).box(on ? pal.hover : .clear, radius: 10)
        .contentShape(Rectangle())
        .hover(Binding { on } set: { if $0 { at = i } })
        .menuRow(rows, i).background(AuditMark(label: r.label)).id(r.id)
        .accessibilityElement(children: .ignore).accessibilityLabel([r.label, r.sub].compactMap { $0 }.joined(separator: ", ")).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { close(); r.run() }
    }
    private func close() { vault.paletteOpen = false }
    private func pick(_ list: [Result], _ i: Int) { guard vault.paletteOpen, list.indices.contains(i) else { return }; close(); list[i].run() }
}

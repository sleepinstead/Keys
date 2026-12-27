import SwiftUI

struct EntryList: View {
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var selecting = false
    @State private var checked = Set<String>()
    @State private var anchor: String?
    @State private var busy = false
    @State private var newMenu = false
    @State private var sortMenu = false
    @State private var moveMenu = false
    @State private var menuAt: CGPoint?
    @State private var menuFor: EntrySummary?
    @State private var focusId: String?
    @State private var searching = false
    @State private var list = ListScroll()
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow

    fileprivate enum Row: Identifiable {
        case letter(String, Int), entry(EntrySummary)
        var id: String { switch self { case .letter(let l, let i): "letter:\(l)\(i)"; case .entry(let e): e.id } }
    }
    private var picking: Bool { selecting || !checked.isEmpty }
    private func stop() { selecting = false; checked = []; anchor = nil }

    private static func rows(_ entries: [EntrySummary], letters: Bool) -> [Row] {
        guard letters else { return entries.map(Row.entry) }
        var out: [Row] = [], last: String?
        for (i, e) in entries.enumerated() {
            // "Éclair" files under E, like the name sort places it; anything that isn't a letter under #.
            let c = e.title.trimmingCharacters(in: .whitespacesAndNewlines).decomposedStringWithCanonicalMapping.unicodeScalars.first
            let letter = c.map { $0.properties.isAlphabetic ? String($0).uppercased() : "#" } ?? "#"
            if letter != last { out.append(.letter(letter, i)); last = letter }
            out.append(.entry(e))
        }
        return out
    }

    var body: some View {
        let entries = vault.visible
        let rows = Self.rows(entries, letters: vault.sort == .name && vault.query.isEmpty)
        let tall = rows.count > 300
        let tops = tall ? Self.tops(rows) : []
        let stop = [focusId, vault.selected].compactMap { $0 }.first { id in entries.contains { $0.id == id } } ?? entries.first?.id
        VStack(spacing: 0) {
            head(entries)
            ScrollViewReader { scroll in
                ScrollView(.vertical) {
                    if entries.isEmpty { empty.padding(EdgeInsets(top: 6, leading: 8, bottom: 12, trailing: 9)) } else {
                        Group {
                            if tall {
                                LongList(rows: rows, tops: tops, list: list) { line($0, entries, stop, tall: true, scroll) }
                            } else {
                                LazyVStack(alignment: .leading, spacing: 0) { ForEach(rows) { line($0, entries, stop, tall: false, scroll) } }
                            }
                        }
                        .padding(EdgeInsets(top: 6, leading: 8, bottom: 12, trailing: 8))
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: vault.selected) { _, id in
                    focusId = id
                    guard let id else { return }
                    if tall { reveal(id, rows) } else if FocusCenter.shared.keyboard { scroll.scrollTo(id) }
                }
            }
            if picking { bulkBar(entries) }
        }
        .overlay(alignment: .trailing) { if !narrow { pal.border.color.frame(width: 1) } }
        .onKeys { k in filterKey(k, entries) }
        .onChange(of: vault.listTitle) { _, _ in self.stop() }
        .contextMenu(at: $menuAt, "Actions for \(menuFor?.title ?? "")") { menuFor.map(menuItems) ?? [] }
        .accessibilityElement(children: .contain).accessibilityLabel(vault.listTitle)
    }

    @ViewBuilder private func line(_ row: Row, _ entries: [EntrySummary], _ stop: String?, tall: Bool, _ scroll: ScrollViewProxy) -> some View {
        switch row {
        case .letter(let l, _):
            Txt(l, 11.5, 600, pal.text4).padding(EdgeInsets(top: 10, leading: 10, bottom: 4, trailing: 10)).frame(height: tall ? 31 : 30, alignment: .top).accessibilityHidden(true)
        case .entry(let e):
            EntryRow(entry: e, picture: !vault.settings.hideIcons[e.type], selected: vault.selected == e.id, picked: picking ? checked.contains(e.id) : nil,
                     menuOpen: menuAt != nil && menuFor?.id == e.id, tabStop: e.id == stop, click: { click(e, entries) }, context: { menuFor = e; menuAt = $0 }, keys: { arrow($0, from: e.id, entries, scroll) })
                .frame(height: tall ? 56 : nil, alignment: .top)
                .id(e.id)
        }
    }
    /// Where each row starts, and where the last one ends.
    private static func tops(_ rows: [Row]) -> [CGFloat] {
        var out: [CGFloat] = [0], y: CGFloat = 0
        out.reserveCapacity(rows.count + 1)
        for r in rows { if case .letter = r { y += 31 } else { y += 56 }; out.append(y) }
        return out
    }
    private func reveal(_ id: String, _ rows: [Row]) { if let i = rows.firstIndex(where: { $0.id == id }) { list.reveal(i) } }

    // ---- header

    private func head(_ entries: [EntrySummary]) -> some View {
        @Bindable var vault = vault
        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Heading(vault.listTitle, 17, lines: 1)
                    // The count keeps the title's letter-spacing, in pixels.
                    Txt("\(entries.count)", 13, 500, pal.text4, lh: 1.2, ls: -0.0196).fixedSize()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: -1) {
                    let t = vault.defaultType
                    SplitBtn(label: "New", icon: Glyph("Plus", 14, 2.2), left: true, tip: Tip(text: "New \(t.inline)", shortcut: "N")) { vault.openEditor(nil, type: t) }
                    SplitBtn(label: "Choose item type", icon: Glyph("ChevronDown", 14), left: false, expanded: newMenu, onDown: true) { newMenu.toggle() }
                        .menu($newMenu, "New item type", heading: "Create") { EntryType.allCases.map { t in MenuItem(t.one, icon: t.icon) { vault.openEditor(nil, type: t) } } }
                }
            }
            .frame(height: 32)
            HStack(spacing: 4) {
                Input("Filter items", text: $vault.query, placeholder: "Filter items", bare: true, key: "filter", height: 30, font: 13.5, radius: 8, padLeft: 31, padRight: 30, onFocus: { searching = $0 })
                    .overlay(alignment: .leading) { Icon("Search", 15).foregroundStyle(pal.text4.color).padding(.leading, 9).allowsHitTesting(false) }
                    .overlay(alignment: .trailing) {
                        if !vault.query.isEmpty {
                            Press(label: "Clear filter", radius: 8, action: { vault.query = "" }) { s in
                                Icon("X", 14, stroke: 2.2).foregroundStyle((s.hover ? pal.text : pal.text4).color).frame(width: 24, height: 24).box(s.fill(pal, pal.muted), radius: 8)
                            }
                            .padding(.trailing, 2)
                            .transition(Motion.reduced ? .identity : .asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity).animation(Motion.ease(0.18)), removal: .identity))
                        } else if !searching { Kbd("/").padding(.trailing, 5) }
                    }
                    .animation(Motion.quick, value: vault.query.isEmpty)
                pal.border.color.frame(width: 1, height: 20).padding(.horizontal, 3)
                IconBtn(picking ? "Done selecting" : "Select items", Glyph("ListChecks"), disabled: entries.isEmpty) { if picking { stop() } else { selecting = true } }
                IconBtn(vault.sort == .name ? "Sorted by name" : "Sorted by recently edited", Glyph(vault.sort == .name ? "ArrowDownAZ" : "Clock3"), expanded: sortMenu, onDown: true) { sortMenu.toggle() }
                    .menu($sortMenu, "Sort items", heading: "Sort by") {
                        [MenuItem("Name", icon: Glyph("ArrowDownAZ"), checked: vault.sort == .name) { vault.sort = .name },
                         MenuItem("Recently edited", icon: Glyph("Clock3"), checked: vault.sort == .recent) { vault.sort = .recent }]
                    }
            }
            .padding(4)
            .box(pal.bg, border: searching ? pal.borderStrong : pal.border, radius: 12)
            .background { if searching { RoundedRectangle(cornerRadius: 15, style: .circular).inset(by: -3).fill(pal.text.alpha(0.07).color) } }
            .animation(Motion.quick, value: searching)
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 13, trailing: 15))
        .lineBelow(pal.border)
    }

    private func filterKey(_ k: KeyEvent, _ entries: [EntrySummary]) -> Bool {
        let c = FocusCenter.shared
        guard c.layers.count == 1, c.current?.key == "filter", k.plain else {
            if k.key == "Escape", picking, c.layers.count == 1 { stop() } // the shell also closes the open item
            return false
        }
        switch k.key {
        case "Escape":
            stop()
            if vault.query.isEmpty { c.blur() } else { vault.query = "" }
        case "ArrowDown", "ArrowUp":
            let i = entries.firstIndex { $0.id == vault.selected } ?? -1
            let next = k.key == "ArrowDown" ? min(entries.count - 1, i + 1) : max(0, i - 1)
            if entries.indices.contains(next) { vault.selected = entries[next].id }
        default: return false
        }
        return true
    }

    @ViewBuilder private var empty: some View {
        if vault.entries?.isEmpty == true {
            EmptyState(icon: Glyph("KeyRound", 20), title: "Nothing saved yet") {
                note("Save your first login, or bring everything over from your browser or another password manager.")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { starters }
                    VStack(spacing: 8) { starters }
                }
                .padding(.top, 12)
            }
        } else if !vault.query.isEmpty {
            EmptyState(icon: Glyph("Search", 20), title: "No matches") { note("Nothing matches “\(vault.query)”. Try part of a website or username.") }
        } else if vault.entries != nil {
            EmptyState(title: "Nothing here yet") { note("Items you add here will show up in this list.") }
        }
    }
    @ViewBuilder private var starters: some View {
        Btn("Add a login", .primary, icon: Glyph("Plus", 15)) { vault.openEditor(nil) }
        Btn("Import", .outline, icon: Glyph("Upload", 15)) { vault.openSettings("backup") }
    }
    private func note(_ s: String) -> some View { Note(s) }

    // ---- rows

    private func click(_ e: EntrySummary, _ entries: [EntrySummary]) {
        let mods = NSApp.currentEvent?.modifierFlags ?? []
        let from = anchor ?? (picking ? nil : vault.selected)
        if mods.contains(.shift), let from, let i = entries.firstIndex(where: { $0.id == from }), let j = entries.firstIndex(where: { $0.id == e.id }) {
            checked.formUnion(entries[min(i, j) ... max(i, j)].map(\.id))
            anchor = e.id
            return
        }
        if picking || mods.contains(.command) || mods.contains(.control) {
            // Starting with ⌘-click keeps the item that was open, like Finder.
            if checked.isEmpty, !selecting, let s = vault.selected { checked = [s] }
            if checked.remove(e.id) == nil { checked.insert(e.id) }
            anchor = e.id
            return
        }
        vault.selected = e.id
    }

    private func arrow(_ k: KeyEvent, from id: String, _ entries: [EntrySummary], _ scroll: ScrollViewProxy) -> Bool {
        guard ["ArrowDown", "ArrowUp", "Home", "End"].contains(k.key), let i = entries.firstIndex(where: { $0.id == id }) else { return false }
        let next = switch k.key { case "Home": 0; case "End": entries.count - 1; case "ArrowDown": min(entries.count - 1, i + 1); default: max(0, i - 1) }
        let to = entries[next].id
        if to == id { return true }
        focusId = to
        if !picking { vault.selected = to }
        if let view = list.view, view.window != nil { reveal(to, Self.rows(entries, letters: vault.sort == .name && vault.query.isEmpty)) } else { scroll.scrollTo(to) }
        focusControl("row:\(to)", visible: true)
        // A far row isn't on the page until the scroll lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { if FocusCenter.shared.current?.key != "row:\(to)" { focusControl("row:\(to)", visible: true) } }
        return true
    }

    private func menuItems(_ e: EntrySummary) -> [MenuItem] {
        func full(_ run: @escaping (Entry) async throws -> Void) -> () -> Void {
            { Task { do { try await run(try await Core.get("/entries/\(e.id)")) } catch { app.fail(error) } } }
        }
        var items = [MenuItem("Edit", icon: Glyph("Pencil", 15), action: full { vault.openEditor($0) })]
        let subtitleOnly = !e.type.fields.isEmpty // its username is made up from its fields
        if !e.username.isEmpty, !subtitleOnly { items.append(MenuItem("Copy username", icon: Glyph("AtSign", 15), separator: true) { Task { await app.copy(e.username, "username", secret: false) } }) }
        if e.hasPassword { items.append(MenuItem("Copy password", icon: Glyph("KeyRound", 15), separator: e.username.isEmpty, action: full { await app.copy($0.password, "password") })) }
        if e.hasTotp { items.append(MenuItem("Copy two-factor code", icon: Glyph("Timer", 15), action: full { if let c = Totp.code($0.totp) { await app.copy(c.code, "two-factor code") } })) }
        if e.type == .card { items.append(MenuItem("Copy card number", icon: Glyph("CreditCard", 15), separator: true, action: full { if let n = $0.details["number"], !n.isEmpty { await app.copy(n, "card number") } })) }
        if let url = safeHref(e.url) { items.append(MenuItem("Open website", icon: Glyph("ExternalLink", 15)) { openLink(url) }) }
        items.append(MenuItem(e.favorite ? "Remove from favorites" : "Add to favorites", icon: Glyph(e.favorite ? "StarOff" : "Star", 15), separator: true, action: full { vault.changed(try await vault.toggleFavorite($0.id, to: !$0.favorite)) }))
        items.append(MenuItem("Delete", icon: Glyph("Trash2", 15), danger: true, separator: true) { Task { await vault.delete(e.id, title: e.title) } })
        return items
    }

    // ---- bulk

    private func bulk(_ gone: [String] = [], _ run: @escaping () async throws -> String) {
        busy = true
        Task {
            do {
                let message = try await run()
                await vault.loadEntries()
                if let s = vault.selected, gone.contains(s) { vault.selected = nil } else { vault.detailVersion += 1 }
                vault.refreshAudit(); vault.refreshTrash()
                if gone.isEmpty { app.toast(message) } else { app.toastDeleted(message, gone) }
                stop()
            } catch { app.fail(error) }
            busy = false
        }
    }

    private func bulkBar(_ entries: [EntrySummary]) -> some View {
        let chosen = entries.filter { checked.contains($0.id) }, ids = chosen.map(\.id), n = plural(ids.count, "item")
        let starred = !chosen.isEmpty && chosen.allSatisfy(\.favorite), off = chosen.isEmpty || busy
        return HStack(spacing: 2) {
            VStack(alignment: .leading, spacing: 0) {
                Txt(chosen.isEmpty ? "Select items" : "\(chosen.count) selected", 13.5, 600)
                TextBtn(chosen.count == entries.count ? "Select none" : "Select all", size: 12.5, padding: false) { checked = chosen.count == entries.count ? [] : Set(entries.map(\.id)); selecting = true }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                IconBtn(starred ? "Remove from favorites" : "Add to favorites", Glyph(starred ? "StarOff" : "Star"), disabled: off) {
                    bulk { try await Core.request("POST", "/entries/update", ["ids": ids, "favorite": !starred]); return starred ? "Removed \(n) from favorites" : "Added \(n) to favorites" }
                }
                if vault.settings.categoriesEnabled {
                    IconBtn("Move to category", Glyph("Folder"), disabled: off, expanded: moveMenu, onDown: true) { moveMenu.toggle() }
                        .menu($moveMenu, "Move to category", heading: "Move to") {
                            func move(_ id: String?, _ name: String) { bulk { try await Core.request("POST", "/entries/update", ["ids": ids, "categoryId": id ?? NSNull()] as [String: Any]); return "Moved \(n) to \(name)" } }
                            return vault.categories.map { c in MenuItem(c.name) { move(c.id, c.name) } } + [MenuItem("No category", separator: !vault.categories.isEmpty) { move(nil, "no category") }]
                        }
                }
                IconBtn("Delete", Glyph("Trash2"), disabled: off, tint: off ? nil : pal.dangerText) { bulk(ids) { try await Core.request("POST", "/entries/delete", ["ids": ids]); return "Moved \(n) to Recently deleted" } }
            }
            .opacity(off ? 0.45 : 1)
            IconBtn("Done selecting", Glyph("X")) { stop() }
        }
        .padding(EdgeInsets(top: 9, leading: 16, bottom: 8, trailing: 11))
        .background(pal.subtle.color)
        .lineAbove(pal.border)
        .accessibilityElement(children: .contain).accessibilityLabel("Selected items")
    }
}

/// `.empty p`
struct Note: View {
    var text: String
    @Environment(\.pal) private var pal
    init(_ t: String) { text = t }
    var body: some View {
        Txt(text, 13.5, 400, pal.text3, align: .center).frame(maxWidth: 34 * ("0" as NSString).size(withAttributes: [.font: Type.ns(13.5)]).width)
    }
}

private struct SplitBtn: View {
    var label: String, icon: Glyph, left: Bool
    var tip: Tip?, expanded: Bool?, onDown = false
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: label, tip: tip, scale: 0.97, radius: 8, expanded: expanded, onDown: onDown, action: action) { s in
            let shape = UnevenRoundedRectangle(topLeadingRadius: left ? 8 : 0, bottomLeadingRadius: left ? 8 : 0, bottomTrailingRadius: left ? 0 : 8, topTrailingRadius: left ? 0 : 8, style: .circular)
            HStack(spacing: 5) {
                Icon(icon.name, icon.size, stroke: icon.stroke)
                if left { Txt(label, 12.5, 550, pal.onPrimary, lines: 1).fixedSize() }
            }
            .foregroundStyle(pal.onPrimary.color)
            .padding(.horizontal, left ? 10 : 0).frame(width: left ? nil : 24, height: 28)
            .background { shape.fill((s.hover ? pal.primaryHover : pal.primary).color) }
            .overlay(alignment: .leading) { if left { shape.strokeBorder(pal.primary.color, lineWidth: 1) } else { pal.onPrimary.alpha(0.22).color.frame(width: 1) } }
            .animation(Motion.quick, value: s.hover)
        }
        .fixedSize()
    }
}

/// The scroll view behind a long list, and which rows it shows.
@MainActor final class ListScroll {
    weak var view: NSScrollView?
    fileprivate var tops: [CGFloat] = [], told = -1 ..< -1
    fileprivate var tell: (Range<Int>) -> Void = { _ in }
    private var watching: [NSObjectProtocol] = []

    fileprivate func attach(_ v: NSScrollView?) {
        guard view !== v else { return }
        watching.forEach(NotificationCenter.default.removeObserver)
        watching = []
        view = v
        told = -1 ..< -1
        guard let clip = v?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            watching.append(NotificationCenter.default.addObserver(forName: name, object: clip, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.look() } })
        }
        look()
    }
    private func at(_ y: CGFloat) -> Int {
        var lo = 0, hi = max(0, tops.count - 2)
        while lo < hi { let mid = (lo + hi) / 2; if tops[mid + 1] <= y { lo = mid + 1 } else { hi = mid } }
        return lo
    }
    fileprivate func look() {
        guard let clip = view?.contentView, tops.count > 1 else { return }
        let top = clip.bounds.minY - 6, first = at(top), last = at(top + clip.bounds.height)
        let next = max(0, first - 8) ..< min(tops.count - 1, last + 9)
        if next != told { told = next; tell(next) }
    }
    /// Scrolls just far enough to show a row.
    func reveal(_ i: Int) {
        guard let view, tops.indices.contains(i + 1) else { return }
        let clip = view.contentView, h = clip.bounds.height, y = clip.bounds.minY
        let to = tops[i] + 6 < y ? tops[i] + 6 : tops[i + 1] + 6 > y + h ? tops[i + 1] + 6 - h : y
        guard to != y else { return }
        clip.scroll(to: NSPoint(x: 0, y: to))
        view.reflectScrolledClipView(clip)
        look()
    }
}
/// Long lists draw only the rows on screen and a few either side, at fixed heights. A view of its own,
/// so scrolling redraws nothing else.
private struct LongList<Line: View>: View {
    var rows: [EntryList.Row], tops: [CGFloat], list: ListScroll
    @ViewBuilder var line: (EntryList.Row) -> Line
    @State private var part = 0 ..< 40
    var body: some View {
        let shown = part.clamped(to: 0 ..< rows.count)
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: tops[shown.lowerBound])
            ForEach(rows[shown], content: line)
            Color.clear.frame(height: tops[rows.count] - tops[shown.upperBound])
        }
        .background(ListProbe(list: list, tops: tops) { part = $0 })
    }
}
private struct ListProbe: NSViewRepresentable {
    var list: ListScroll, tops: [CGFloat]
    var tell: (Range<Int>) -> Void
    func makeNSView(context: Context) -> GhostView {
        let v = GhostView()
        v.onWindow = { [weak v] on in MainActor.assumeIsolated { list.attach(on ? v?.enclosingScrollView : nil) } }
        return v
    }
    func updateNSView(_ v: GhostView, context: Context) {
        list.tell = tell
        if list.tops != tops { list.tops = tops; DispatchQueue.main.async { list.look() } }
    }
}

struct EntryRow: View {
    var entry: EntrySummary
    var picture: Bool, selected: Bool, picked: Bool?, menuOpen: Bool, tabStop: Bool
    var click: () -> Void, context: (CGPoint) -> Void, keys: (KeyEvent) -> Bool
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: entry.title, key: "row:" + entry.id, radius: 10, ring: false, tabStop: tabStop, selected: selected || picked == true, keys: keys, action: click) { s in
            HStack(spacing: 11) {
                if let picked {
                    Circle().fill((picked ? pal.primary : .clear).color).overlay { Circle().strokeBorder((picked ? pal.primary : pal.borderStrong).color, lineWidth: 1.5) }
                        .overlay { if picked { Icon("Check", 12, stroke: 3, color: pal.onPrimary) } }.frame(width: 18, height: 18)
                }
                if picture { Monogram(title: entry.title, icon: entry.icon) }
                VStack(alignment: .leading, spacing: 0) {
                    Txt(entry.title, 14, 550, lines: 1)
                    Txt(entry.subtitle, 12.5, 400, pal.text3, lines: 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if entry.favorite { Icon("Star", 13, color: pal.favorite, fill: pal.favorite).accessibilityLabel("Favorite") }
            }
            .padding(EdgeInsets(top: 8, leading: picture ? 9 : 13, bottom: 8, trailing: 9))
            .frame(minHeight: 52)
            .box(selected || s.down ? pal.active : s.hover || menuOpen || picked == true ? pal.hover : .clear, border: selected ? pal.border : .clear, radius: 10)
            .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: s.hover)
            .overlay { if s.focus { RoundedRectangle(cornerRadius: 10, style: .circular).strokeBorder(pal.text3.color, lineWidth: 1.5) } }
        }
        .onRightClick(context)
        .accessibilityValue(entry.subtitle)
    }
}

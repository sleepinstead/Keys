import SwiftUI

/// Sidebar, list and detail, or one of the pages, with the dialogs over them.
struct VaultShell: View {
    @Bindable var vault: VaultModel
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    @Environment(\.windowSize) private var win
    /// In a narrow window the item slides away on Back, and stays what it was until it's out of sight.
    @State private var leaving: String?

    var body: some View {
        let small = win.width <= 1180
        let side: CGFloat = small ? 220 : 240, list: CGFloat = small ? 296 : 336
        ZStack(alignment: .topLeading) {
            if narrow {
                VStack(spacing: 0) {
                    topbar
                    workspace(list: win.width).frame(maxHeight: .infinity)
                }
                pal.overlay.color.opacity(vault.navOpen ? 1 : 0).allowsHitTesting(vault.navOpen)
                    .animation(Motion.ease(0.25), value: vault.navOpen)
                    .onTapGesture { vault.navOpen = false }
                let w = min(290, win.width * 0.86)
                Sidebar(vault: vault)
                    .frame(width: w).lineTrailing(pal.border)
                    .background { if vault.navOpen { BoxShadow(layers: pal.shadowLG, radius: 0) } }
                    .offset(x: vault.navOpen ? 0 : -w * 1.04)
                    .animation(Motion.ease(0.3), value: vault.navOpen)
                    .disabled(!vault.navOpen)
                    .environment(\.layerID, vault.navOpen ? 0 : -1)
            } else {
                HStack(spacing: 0) {
                    Sidebar(vault: vault).frame(width: side).environment(\.focusGroup, 0)
                    workspace(list: list)
                        .background(pal.bg.color)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .circular))
                        .overlay { RoundedRectangle(cornerRadius: 16, style: .circular).strokeBorder(pal.border.color, lineWidth: 1).allowsHitTesting(false) }
                        .padding(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 8))
                }
                .background(pal.subtle.color)
            }
        }
        .background(pal.bg.color)
        .environment(vault)
        .onKeys(shortcut)
        .layer(vault.editor != nil) { _ in Held(vault.editor) { EditorDialog(session: $0).id($0.id) }.environment(vault).environment(vault.app) }
        .layer(vault.paletteOpen) { _ in CommandPalette().environment(vault).environment(vault.app) }
        .layer(vault.settingsOpen) { _ in SettingsDrawer().environment(vault).environment(vault.app) }
        .onChange(of: vault.selected) { _, now in
            if let now { leaving = now } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if vault.selected == nil { leaving = nil } } }
        }
        .onChange(of: vault.navOpen) { _, open in focusControl(open ? "nav:all" : "menu") }
        // After unlocking, typing goes straight to the filter.
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focusControl("filter") } }
    }

    private var topbar: some View {
        HStack {
            IconBtn("Menu", Glyph("Menu", 19), expanded: nil, key: "menu") { vault.navOpen = true }
            Spacer()
            IconBtn("Search", Glyph("Search", 18), shortcut: "⌘K") { vault.paletteOpen = true }
        }
        .padding(.leading, Chrome.shared.full ? 8 : Chrome.clear).padding(.trailing, 8).frame(height: 52).overlay { Txt("Keys", 15, 650, ls: -0.02).allowsHitTesting(false) }.lineBelow(pal.border)
    }

    private func workspace(list: CGFloat) -> some View {
        Swap(vault.page.pane, alignment: .topLeading) {
            switch vault.page {
            case .items:
                if narrow {
                    ZStack(alignment: .topLeading) {
                        EntryList()
                        detail.background(pal.bg.color).offset(x: vault.selected == nil ? win.width : 0).animation(Motion.ease(0.3), value: vault.selected == nil)
                    }
                    .clipped()
                } else {
                    HStack(spacing: 0) {
                        EntryList().frame(width: list).environment(\.focusGroup, 1)
                        detail.environment(\.focusGroup, 2)
                    }
                    .padding(1)
                }
            case .generator: GeneratorPage()
            case .audit: AuditPage()
            case .trash: TrashPage()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var detail: some View {
        ZStack {
            if let id = vault.selected ?? (narrow ? leaving : nil) {
                EntryDetail(id: id)
            } else {
                EmptyState(title: vault.entries?.isEmpty == false ? "Select an item" : "Nothing to show yet") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach([("⌘K", "Search everything"), ("N", "New item"), ("/", "Filter this list")], id: \.0) { k, t in
                            HStack(spacing: 8) { Kbd(k); Txt(t, 13, 400, pal.text3) }
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Global shortcuts. Dialogs, menus and the palette sit on newer layers and get keys first.
    private func shortcut(_ k: KeyEvent) -> Bool {
        let center = FocusCenter.shared, dialog = center.layers.count > 1 || vault.settingsOpen
        let mod = k.mods.contains(.command) || k.mods.contains(.control)
        if mod, k.shift, k.key.lowercased() == "l" { vault.app.lock(); return true }
        if mod, k.key.lowercased() == "k" { if !dialog { vault.paletteOpen.toggle() }; return true }
        if mod, k.key == "," { if !dialog { vault.openSettings() }; return true }
        if vault.navOpen, k.key == "Escape" { vault.navOpen = false; return true }
        if dialog || mod || k.mods.contains(.option) || k.typing { return false }
        switch k.key.count == 1 ? k.key.lowercased() : k.key { // letters also work with Caps Lock on
        case "/":
            if !vault.page.isItems { vault.page = .items(.all) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focusControl("filter") }
        case "n": vault.openEditor(nil)
        case "e" where vault.page.isItems && vault.selected != nil: vault.editItem(vault.selected!)
        case "ArrowDown", "ArrowUp":
            let list = vault.visible, key = center.current?.key ?? ""
            guard vault.page.isItems, !list.isEmpty, center.current == nil || !(key.hasPrefix("row:") || (center.current?.group ?? 1) != 1) else { return false }
            let i = list.firstIndex { $0.id == vault.selected }
            let next = i.map { k.key == "ArrowDown" ? min(list.count - 1, $0 + 1) : max(0, $0 - 1) } ?? (k.key == "ArrowDown" ? 0 : list.count - 1)
            vault.selected = list[next].id
            focusControl("row:\(list[next].id)")
        case "Escape":
            let key = center.current?.key ?? ""
            guard vault.selected != nil || key.hasPrefix("row:") || key.hasPrefix("nav:") else { return false }
            vault.selected = nil
            center.blur()
        default: return false
        }
        return true
    }
}

extension View { func lineTrailing(_ c: RGBA) -> some View { overlay(alignment: .trailing) { c.color.frame(width: 1).allowsHitTesting(false) } } }

// ----------------------------------------------------------------- sidebar

private let tones: [String: RGBA] = ["gray": RGBA(0x737373), "yellow": RGBA(0xca8a04), "blue": RGBA(0x2563eb), "orange": RGBA(0xea580c), "violet": RGBA(0x7c3aed), "teal": RGBA(0x0d9488),
    "pink": RGBA(0xdb2777), "cyan": RGBA(0x0891b2), "lime": RGBA(0x65a30d), "indigo": RGBA(0x4f46e5), "amber": RGBA(0xd97706), "rose": RGBA(0xe11d48), "emerald": RGBA(0x059669),
    "sky": RGBA(0x0284c7), "red": RGBA(0xdc2626), "green": RGBA(0x16a34a)]
private let categoryTones = ["pink", "cyan", "lime", "indigo", "amber", "rose", "emerald", "sky"]

private struct NavItem: View {
    var key: String
    var label: String
    var icon: AnyView
    var count = 0
    var tone = "gray"
    var active = false, menuOpen = false
    var context: ((CGPoint) -> Void)?
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: label, key: "nav:" + key, radius: 8, ring: false, selected: active, action: action) { s in
            let lit = active || s.hover || menuOpen
            HStack(spacing: 9) {
                icon.foregroundStyle((active ? pal.text : pal.text3).color).frame(width: 16)
                Txt(label, 13.5, 500, lit ? pal.text : pal.text2, lines: 1).frame(maxWidth: .infinity, alignment: .leading)
                if count > 0 {
                    let t = tones[tone] ?? tones["gray"]!
                    Txt("\(count)", 11, 500, pal.dark ? t.oklab(0.72, pal.badgeInk) : t.oklab(0.7, pal.badgeInk), lh: 1, tabular: true).fixedSize()
                        .padding(.horizontal, 5).frame(minWidth: 20).frame(height: 18).box(t.alpha(pal.dark ? 0.24 : 0.15), radius: 6)
                }
            }
            .padding(.horizontal, 9).frame(height: 32)
            .box(s.down ? pal.active : active ? pal.bg : lit ? pal.hover : .clear, border: active ? pal.border : .clear, radius: 8)
            .overlay { if s.focus { RoundedRectangle(cornerRadius: 8, style: .circular).strokeBorder(pal.text3.color, lineWidth: 1.5) } }
            .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: lit)
        }
        .overlay { if let context { Color.clear.allowsHitTesting(false).onRightClick(context) } }
        .accessibilityValue(count > 0 ? "\(count)" : "")
    }
}

struct Sidebar: View {
    var vault: VaultModel
    @State private var adding = false
    @State private var name = ""
    @State private var color: String?
    @State private var editing: String?
    @State private var editName = ""
    @State private var menuAt: CGPoint?
    @State private var menuType: EntryType?
    @State private var menuCategory: Category?
    @State private var headHover = false
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow

    private func on(_ f: Filter) -> Bool { vault.page == .items(f) }

    var body: some View {
        let entries = vault.entries ?? []
        let byType = Dictionary(grouping: entries, by: \.type).mapValues(\.count)
        let byCategory = Dictionary(grouping: entries.filter { $0.categoryId != nil }, by: { $0.categoryId! }).mapValues(\.count)
        VStack(spacing: 12) {
            Press(label: "Search", radius: 10, action: { vault.paletteOpen = true }) { s in
                HStack(spacing: 8) {
                    Icon("Search", 15)
                    Txt("Search", 13.5, 400, s.hover ? pal.text3 : pal.text4).frame(maxWidth: .infinity, alignment: .leading)
                    Kbd("⌘K")
                }
                .foregroundStyle((s.hover ? pal.text3 : pal.text4).color)
                .padding(.leading, 11).padding(.trailing, 8).frame(height: 34)
                .box(s.fill(pal, pal.bg, pal.bg), border: s.hover ? pal.borderStrong : pal.border, radius: 10)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(spacing: 1) {
                        NavItem(key: "all", label: "All items", icon: AnyView(Icon("Layers")), count: entries.count, active: on(.all)) { vault.select(.items(.all)) }
                        NavItem(key: "favorites", label: "Favorites", icon: AnyView(Icon("Star")), count: entries.filter(\.favorite).count, tone: "yellow", active: on(.favorites)) { vault.select(.items(.favorites)) }
                    }
                    heading("Types")
                    VStack(spacing: 1) {
                        ForEach(EntryType.allCases, id: \.self) { t in
                            NavItem(key: "type:\(t)", label: t.many, icon: AnyView(Icon(t.icon.name)), count: byType[t] ?? 0, tone: ["login": "blue", "note": "orange", "apiKey": "violet", "recovery": "teal", "card": "emerald", "identity": "sky"][t.rawValue]!,
                                    active: on(.type(t)), menuOpen: menuAt != nil && menuType == t, context: { menuType = t; menuCategory = nil; menuAt = $0 }) { vault.select(.items(.type(t))) }
                        }
                    }
                    heading("Tools")
                    VStack(spacing: 1) {
                        NavItem(key: "generator", label: "Generator", icon: AnyView(Icon("Sparkles")), active: vault.page == .generator) { vault.select(.generator) }
                        NavItem(key: "audit", label: "Security audit", icon: AnyView(Icon("ShieldCheck")), count: vault.auditCount ?? 0, tone: "red", active: vault.page == .audit) { vault.select(.audit) }
                        NavItem(key: "trash", label: "Recently deleted", icon: AnyView(Icon("Trash2")), count: vault.trashCount, active: vault.page == .trash) { vault.select(.trash) }
                        NavItem(key: "settings", label: "Settings", icon: AnyView(Icon("SlidersHorizontal"))) { vault.openSettings() }
                    }
                    if vault.settings.categoriesEnabled { categories(byCategory) }
                }
                .padding(EdgeInsets(top: 2, leading: 4, bottom: 6, trailing: 4))
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.horizontal, -4)
            foot
        }
        .padding(EdgeInsets(top: Chrome.shared.full ? (narrow ? 0 : 20) : Chrome.strip - 2, leading: 10, bottom: 10, trailing: 10))
        .background(pal.subtle.color)
        .contextMenu(at: $menuAt, menuType?.many ?? menuCategory?.name ?? "Actions", items: menuItems)
        .accessibilityElement(children: .contain).accessibilityLabel("Main")
    }

    private func heading(_ s: String) -> some View {
        Txt(s, 12, 550, pal.text4, lh: 1.2, ls: -0.015).accessibilityAddTraits(.isHeader).padding(EdgeInsets(top: 16, leading: 8, bottom: 4, trailing: 8))
    }

    @ViewBuilder private func categories(_ counts: [String: Int]) -> some View {
        HStack(spacing: 0) {
            heading("Categories")
            Spacer(minLength: 0)
            IconBtn("New category", Glyph("Plus", 14), size: 22, radius: 6, side: .right) { name = ""; color = nil; adding = true }
                .padding(.top, 12).opacity(headHover ? 1 : 0).animation(Motion.quick, value: headHover)
        }
        .padding(.trailing, 4)
        .contentShape(Rectangle())
        .hover($headHover)
        VStack(spacing: 1) {
            ForEach(Array(vault.categories.enumerated()), id: \.element.id) { i, c in
                if editing == c.id {
                    CategoryField(label: "New name for \(c.name)", placeholder: "", color: c.color, menuLabel: "Folder colour for \(c.name)", text: $editName, setColor: { v in Task { _ = await vault.editCategory(c.id, color: .some(v)) } },
                                  submit: { save(c) }, cancel: { editing = nil }, blur: { save(c) })
                } else {
                    NavItem(key: "cat:\(c.id)", label: c.name, icon: AnyView(FolderIcon(color: c.color)), count: counts[c.id] ?? 0, tone: c.color ?? categoryTones[i % 8], active: on(.category(c.id)),
                            menuOpen: menuAt != nil && menuCategory?.id == c.id, context: { menuCategory = c; menuType = nil; menuAt = $0 }) { vault.select(.items(.category(c.id))) }
                }
            }
            // No animation: the field swaps straight for the new category, so the list never jumps.
            if adding {
                CategoryField(label: "New category name", placeholder: "Category name", color: color, menuLabel: "Folder colour for the new category", text: $name, setColor: { color = $0 },
                              submit: add, cancel: { adding = false }, blur: { if name.trimmingCharacters(in: .whitespaces).isEmpty { adding = false } })
            }
        }
    }

    private func save(_ c: Category) {
        guard editing == c.id else { return }
        let next = editName.trimmingCharacters(in: .whitespaces)
        if next.isEmpty || next == c.name { editing = nil; return }
        Task { if await vault.editCategory(c.id, name: next) { editing = nil } }
    }
    private func add() {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { adding = false; return }
        Task { if await vault.addCategory(n, color) { name = ""; color = nil; adding = false } }
    }

    private func menuItems() -> [MenuItem] {
        if let t = menuType {
            return [MenuItem("Show \(t.many.lowercased())", icon: Glyph("FolderOpen", 15)) { vault.select(.items(.type(t))) },
                    MenuItem("New \(t.inline)", icon: Glyph("Plus", 15)) { vault.openEditor(nil, type: t) }]
        }
        guard let c = menuCategory else { return [] }
        return [MenuItem("Show items", icon: Glyph("FolderOpen", 15)) { vault.select(.items(.category(c.id))) },
                MenuItem("New login here", icon: Glyph("Plus", 15)) { vault.openEditor(nil, category: c.id) },
                MenuItem("Rename", icon: Glyph("Pencil", 15), separator: true) { editName = c.name; editing = c.id },
                MenuItem("Delete category…", icon: Glyph("Trash2", 15), danger: true, separator: true) { Task { await vault.deleteCategory(c) } }]
    }

    private var foot: some View {
        VStack(spacing: 8) {
            if let sync = vault.sync, !sync.conflicts.isEmpty {
                Press(label: "Merge conflicts", radius: 10, action: { vault.openSettings("sharing") }) { s in
                    HStack(spacing: 7) {
                        Icon("TriangleAlert", 14, color: RGBA(0xd97706))
                        Txt(sync.conflicts.count == 1 ? "A conflicting copy to merge" : "\(sync.conflicts.count) conflicting copies to merge", 12.5, lines: 1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .box(RGBA(0xf59e0b).alpha(s.down ? 0.2 : 0.1), border: RGBA(0xf59e0b).srgb(0.35, pal.border), radius: 10)
                }
                .padding(.bottom, 8)
            }
            if let sync = vault.sync, let first = sync.devices.first {
                HStack(spacing: 7) {
                    Circle().fill(RGBA(0x22c55e).color).frame(width: 7, height: 7).background(Circle().inset(by: -3).fill(RGBA(0x22c55e).alpha(0.2).color))
                    Txt("Also open on \(first.name)\(sync.devices.count > 1 ? " +\(sync.devices.count - 1)" : "")", 12.5, 400, pal.text3, lines: 1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4).padding(.bottom, 8)
                .help(sync.devices.map(\.name).joined(separator: ", "))
            }
            HStack(spacing: 8) { LockButton(vault: vault); ThemeButton(vault: vault) }
        }
        .padding(.top, 11).lineAbove(pal.border)
    }
}

/// The colour button and name field for a new or renamed category.
private struct CategoryField: View {
    var label: String, placeholder: String
    var color: String?
    var menuLabel: String
    @Binding var text: String
    var setColor: (String?) -> Void
    var submit: () -> Void, cancel: () -> Void, blur: () -> Void
    @State private var colors = false
    @State private var typing = false
    var body: some View {
        HStack(spacing: 4) {
            Press(label: "Folder colour", tip: Tip(text: "Folder colour"), scale: 0.94, radius: 6, expanded: colors, onDown: true, action: { colors.toggle() }) { _ in FolderIcon(color: color).frame(width: 22, height: 22) }
                .layer(colors) { r in Placement(anchor: r) { ColorPopover(label: menuLabel, value: color, anchor: r, change: setColor) { colors = false; focusControl("category-field") } } }
            Input(label, text: Binding { text } set: { text = String($0.prefix(60)) }, placeholder: placeholder, size: .sm, key: "category-field", onFocus: { on in
                typing = on
                // Leaving the field saves, like renaming in Finder; the colour menu doesn't count as leaving.
                if !on { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { if !typing, !colors { blur() } } }
            }, onSubmit: submit)
        }
        .padding(.vertical, 3)
        .onKeys { k in if k.key == "Escape", typing, !colors { cancel(); return true }; return false }
        .onAppear { focusControl("category-field") }
    }
}

private struct ThemeButton: View {
    var vault: VaultModel
    @Environment(\.pal) private var pal
    var body: some View {
        let all = [("system", "Match system", "Monitor"), ("light", "Light", "Sun"), ("dark", "Dark", "Moon")]
        let i = all.firstIndex { $0.0 == vault.settings.appearance } ?? 0, now = all[i], next = all[(i + 1) % 3]
        Press(label: "Theme: \(now.1). Switch to \(next.1)", tip: Tip(text: "Theme: \(now.1)", sub: "Click for \(next.1.lowercased())"), scale: 0.94, radius: 19, action: { vault.patch(["appearance": next.0]) }) { s in
            Icon(now.2, 16).foregroundStyle((s.hover ? pal.text : pal.text2).color).frame(width: 38, height: 38).box(s.hover ? pal.borderStrong : pal.active, radius: 19)
                .animation(Motion.quick, value: s.hover)
        }
    }
}

/// The Lock button's tooltip says when the vault will lock itself.
private struct LockButton: View {
    var vault: VaultModel
    @State private var now = nowMs()
    @Environment(\.pal) private var pal
    var body: some View {
        let left = vault.expiresAt.map { max(0, $0 - now) } ?? vault.settings.autoLockMinutes * 60000
        let secs = Int((left / 1000).rounded())
        let note = secs <= 60 ? "Locks in \(secs)s if idle" : "Locks after \(Int((Double(secs) / 60).rounded(.up))) min idle"
        Press(label: "Lock now. \(note)", tip: Tip(text: "Lock now", sub: note, shortcut: "⌘⇧L"), scale: 0.97, radius: 12, action: { vault.app.lock() }) { s in
            HStack(spacing: 7) { Icon("Lock"); Txt("Lock", 14, 500, pal.dangerText) }
                .foregroundStyle(pal.dangerText.color)
                .frame(maxWidth: .infinity).frame(height: 38)
                .box(s.hover ? pal.danger.srgb(0.1, pal.dangerSoft) : pal.dangerSoft, radius: 12)
                .animation(Motion.quick, value: s.hover)
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in now = nowMs() }
    }
}

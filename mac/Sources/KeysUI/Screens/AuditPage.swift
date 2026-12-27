import SwiftUI

private struct Issue { var key: String, label: String, explain: String, tone: RGBA, seg: RGBA }
private let issues = [
    Issue(key: "breached", label: "Breached", explain: "Seen in public data breaches. Change these first.", tone: Badge.bad, seg: RGBA(0xdc2626)),
    Issue(key: "weak", label: "Weak", explain: "Short or predictable enough to be guessed.", tone: Badge.warn, seg: RGBA(0xf97316)),
    Issue(key: "reused", label: "Reused", explain: "Used on more than one account, so one leak exposes them all.", tone: RGBA(0x737373), seg: RGBA(0xeab308)),
    Issue(key: "outdated", label: "Old", explain: "Not changed in a long time.", tone: RGBA(0x737373), seg: RGBA(0xa3a3a3)),
]
private func ageText(_ days: Double) -> String { days >= 365 ? plural(Int((days / 365).rounded()), "year") : plural(Int((days / 30).rounded()), "month") }

struct AuditPage: View {
    @Environment(VaultModel.self) private var vault
    @Environment(AppModel.self) private var app
    @State private var report: AuditReport?
    @State private var filter: String?
    @State private var checking = false
    @State private var loading = false
    @State private var reviewing = false
    @State private var run = 0
    @State private var error: String?
    @State private var seq = 0
    @State private var menuAt: CGPoint?
    @State private var target: AuditItem?
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow

    var body: some View {
        ZStack {
            if let report { page(report) } else if let error { FormError(error, center: true) } else { AuditLoading(days: vault.settings.outdatedDays, breaches: vault.settings.breachCheckEnabled) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .contextMenu(at: $menuAt, target.map { "Actions for \($0.title)" } ?? "Actions") { target.map(menu) ?? [] }
        .layer(reviewing) { _ in
            DuplicatesDialog(groups: report?.duplicateGroups ?? [], close: { reviewing = false }) { n in
                reviewing = false
                app.toast("Removed \(plural(n, "duplicate login"))")
                vault.reloadAll()
                Task { await load() }
            }
        }
    }

    // ---- loading

    private func load(manual: Bool = false) async {
        seq += 1
        let mine = seq
        loading = true
        error = nil
        do {
            async let wait: Void? = manual ? try? await Task.sleep(for: .milliseconds(450)) : nil
            let r: AuditReport = try await Core.get("/audit")
            _ = await wait
            guard mine == seq else { return }
            report = r
            vault.report(r)
            run += 1
            if manual {
                let n = r.items.filter { !$0.issues.isEmpty }.count
                app.toast(n == 0 ? "Audit complete. Everything looks healthy" : "Audit complete. \(plural(n, "login")) need\(n == 1 ? "s" : "") attention")
            }
        } catch { if mine == seq { self.error = error.localizedDescription } }
        if mine == seq { loading = false }
    }

    private func checkBreaches() {
        checking = true
        error = nil
        Task {
            do {
                if !vault.settings.breachCheckEnabled { try await vault.updateSettings(["breachCheckEnabled": true]) }
                seq += 1
                let mine = seq
                loading = false
                let r: AuditReport = try await Core.send("POST", "/audit/breaches", [String: Any]())
                if mine == seq {
                    report = r
                    vault.report(r)
                    app.toast(r.totals.breached > 0 ? "\(plural(r.totals.breached, "password")) found in known breaches" : "None of your passwords are in known breaches")
                }
            } catch { app.fail(error) } // the button is far below the top of the page, where `error` shows
            checking = false
        }
    }

    private func menu(_ i: AuditItem) -> [MenuItem] {
        var out = [MenuItem("Open item", icon: Glyph("PanelRightOpen", 15)) { vault.openItem(i.id) }]
        if !i.username.isEmpty { out.append(MenuItem("Copy username", icon: Glyph("AtSign", 15), separator: true) { Task { await app.copy(i.username, "username", secret: false) } }) }
        out.append(MenuItem("Copy password", icon: Glyph("KeyRound", 15), separator: i.username.isEmpty) {
            Task { do { let e: Entry = try await Core.get("/entries/\(i.id)"); await app.copy(e.password, "password") } catch { app.fail(error) } }
        })
        if let u = safeHref(i.url) { out.append(MenuItem("Open website to change it", icon: Glyph("ExternalLink", 15)) { openLink(u) }) }
        out.append(MenuItem("Delete", icon: Glyph("Trash2", 15), danger: true, separator: true) { Task { await vault.delete(i.id, title: i.title); await load() } })
        return out
    }

    // ---- page

    private func page(_ r: AuditReport) -> some View {
        let t = r.totals, flagged = r.items.filter { !$0.issues.isEmpty }
        return PageView(title: "Security audit", lede: t.logins == 0 ? "Add a few logins and Keys will check them for weak, reused and old passwords." : flagged.isEmpty ? "All \(plural(t.logins, "login")) look healthy." : "\(flagged.count) of \(plural(t.logins, "login")) need attention.") {
            ReCheck(loading: loading) { if !loading { Task { await load(manual: true) } } }
        } content: { w in
            if w > sideBySide {
                MainSide(side: 340, gap: 16, top: 24) { column(r, flagged) } aside: { side(r) }
            } else { VStack(spacing: 16) { column(r, flagged); side(r) } }
        }
    }

    private func column(_ r: AuditReport, _ flagged: [AuditItem]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if r.totals.logins > 0 { summary(r, flagged) }
            if let error { FormError(error).transition(.opacity) }
            if r.totals.logins > 0 { results(r, flagged) }
        }
    }

    private func summary(_ r: AuditReport, _ flagged: [AuditItem]) -> some View {
        let t = r.totals, h = r.health
        let gauge = Gauge(value: h).id(run)
        let line = "\(plural(t.logins, "login")) checked, \(t.logins - flagged.count) healthy.\(flagged.isEmpty ? "" : " Fixing breached and weak passwords raises the score most.")"
        let words = VStack(alignment: .leading, spacing: 0) {
            Badge(text: h >= 80 ? "Good" : h >= 50 ? "Fair" : "At risk", tone: h >= 80 ? Badge.good : h >= 50 ? Badge.warn : Badge.bad)
            Heading(h >= 80 ? "Your passwords are in good shape" : h >= 50 ? "A few things to tidy up" : "Some passwords need fixing", 18).padding(.top, 12)
            Txt(line, 13.5, 400, pal.text3, lh: 1.5).padding(.top, 6)
            HealthBar(items: r.items).padding(.top, 14)
        }
        // Under the gauge, the words take the width of their one line of text.
        let natural = (line as NSString).size(withAttributes: [.font: Type.ns(13.5)]).width
        return VStack(spacing: 0) {
            Group {
                if narrow { VStack(spacing: 28) { gauge; words.frame(maxWidth: ceil(natural), alignment: .leading) }.frame(maxWidth: .infinity) } else { HStack(spacing: 28) { gauge; words.frame(maxWidth: .infinity, alignment: .leading) } }
            }
            .padding(EdgeInsets(top: 24, leading: 20, bottom: 24, trailing: 28))
            AutoGrid(min: 0, gap: 8, fixed: 2) { ForEach(issues, id: \.key) { issue($0, r) } }
                .padding(12).padding(.top, 1).lineAbove(pal.border)
            if t.duplicates > 0 {
                HStack(spacing: 14) {
                    Icon("Layers", 16).foregroundStyle(pal.text2.color).frame(width: 32, height: 32).box(pal.bg, border: pal.border, radius: 8)
                    VStack(alignment: .leading, spacing: 0) {
                        Txt(plural(t.duplicates, "duplicate login"), 13.5, 550)
                        Txt("Same site, username and password as another login, often from importing twice.", 12.5, 400, pal.text3)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Btn("Review", .outline, .sm) { reviewing = true }
                }
                .padding(EdgeInsets(top: 15, leading: 20, bottom: 14, trailing: 16)).background(pal.subtle.color).lineAbove(pal.border)
            }
        }
        .padding(1).clipShape(RoundedRectangle(cornerRadius: 16, style: .circular)).box(pal.bg, border: pal.border, radius: 16)
        .accessibilityElement(children: .contain).accessibilityLabel("Summary")
    }

    private func issue(_ i: Issue, _ r: AuditReport) -> some View {
        let t = r.totals, count = ["breached": t.breached, "weak": t.weak, "reused": t.reused, "outdated": t.outdated][i.key]!
        let unchecked = i.key == "breached" && t.unchecked == t.logins, on = filter == i.key, off = count == 0 && !on
        let text = unchecked ? "Not checked yet. Run a breach check to find out." : count == 0 ? (i.key == "reused" ? "Every login has its own password." : "None.")
            : i.key == "breached" ? "Seen in known data breaches. Change these first." : i.key == "weak" ? "Quick to guess. Replace them with generated passwords."
            : i.key == "reused" ? "\(plural(r.reusedGroups.count, "password")) shared across \(plural(count, "login"))." : "Unchanged for over \(ageText(vault.settings.outdatedDays))."
        return Press(label: i.label, disabled: off, radius: 10, selected: on, action: { filter = on ? nil : i.key }) { s in
            HStack(spacing: 12) {
                Circle().fill(i.seg.color).frame(width: 7, height: 7).opacity(off ? 0.35 : 1)
                VStack(alignment: .leading, spacing: 2) { Txt(i.label, 14, 550, off ? pal.text3 : pal.text); Txt(text, 13, 400, pal.text3) }.frame(maxWidth: .infinity, alignment: .leading)
                Txt(unchecked ? "–" : "\(count)", 20, 600, off ? pal.text4 : pal.text, ls: -0.02, tabular: true, align: .trailing).frame(minWidth: 26, alignment: .trailing)
                Icon("ChevronRight", 16).foregroundStyle(pal.text4.color).rotationEffect(.degrees(on ? 90 : 0)).animation(Motion.quick, value: on).opacity(off ? 0 : 1)
            }
            .padding(.horizontal, 15).padding(.vertical, 13).frame(maxHeight: .infinity).frame(minHeight: 68)
            .box(s.fill(pal, pal.hover, on ? pal.subtle : .clear), border: on ? pal.borderStrong : .clear, radius: 10)
            .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: s.hover)
        }
        .accessibilityValue("\(unchecked ? "–" : "\(count)"). \(text)")
    }

    @ViewBuilder private func results(_ r: AuditReport, _ flagged: [AuditItem]) -> some View {
        let shown = filter.map { f in r.items.filter { $0.issues.contains(f) } } ?? flagged
        let kind = issues.first { $0.key == filter }, n = r.totals.logins
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) { Heading(kind?.label ?? "Needs attention", 16); Txt(kind?.explain ?? "Worst first. Select an item to fix it.", 13, 400, pal.text3) }
            if shown.isEmpty {
                EmptyState(title: kind.map { "No \($0.label.lowercased()) passwords" } ?? "Nothing to fix") {
                    Note((kind == nil ? (n == 1 ? "Your login has a strong, unique, recently changed password." : "All \(n) logins have strong, unique, recently changed passwords.") : n == 1 ? "Your login isn’t flagged for this." : "None of your \(n) logins are flagged for this.")
                        + (r.totals.unchecked > 0 && (filter == nil || filter == "breached") ? (n == 1 ? " Run a breach check to see if it appears in a known leak." : " Run a breach check to see if any appear in known leaks.") : ""))
                }
            } else if filter == "reused" {
                let byID = Dictionary(r.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let groups = r.reusedGroups.map { $0.compactMap { byID[$0] } }.filter { $0.count > 1 }.sorted { $0.count > $1.count }
                LazyVStack(spacing: 14) {
                    ForEach(Array(groups.enumerated()), id: \.element[0].id) { i, g in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                Txt("\(i + 1)", 12, 400, pal.text3, tabular: true).frame(width: 26, height: 26).box(pal.subtle, border: pal.border, radius: 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    Txt("Same password on \(g.count) logins", 14, 600)
                                    Txt("\(StrengthWords.words[g[0].score]) password\((g[0].breachCount ?? 0) > 0 ? " · in breaches \(g[0].breachCount!.formatted())×" : "") · change it on all but one of these sites", 12.5, 400, pal.text3)
                                }
                            }
                            .padding(.horizontal, 2)
                            RowGroup(items: g) { row($0, only: ["breached", "weak"]) }
                        }
                    }
                }
            } else { RowGroup(items: shown) { row($0) }.id(filter) }
        }
    }

    private func row(_ i: AuditItem, only: [String]? = nil) -> some View {
        AuditRow(item: i, picture: !vault.settings.hideIcons.login, issues: i.issues.filter { only?.contains($0) ?? true }, open: menuAt != nil && target?.id == i.id, click: { vault.openItem(i.id) }) { target = i; menuAt = $0 }
    }

    private func side(_ r: AuditReport) -> some View {
        let last = r.items.compactMap(\.breachCheckedAt).max(), on = vault.settings.breachCheckEnabled
        return VStack(spacing: 14) {
            Card(pad: EdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)) {
                VStack(alignment: .leading, spacing: 14) {
                    Group { if checking { Radar(size: 18) } else { Icon("ShieldAlert", 18) } }.foregroundStyle(pal.text2.color).frame(width: 36, height: 36).box(pal.subtle, border: pal.border, radius: 10)
                    VStack(alignment: .leading, spacing: 4) {
                        Heading("Check against known breaches", 14.5)
                        Txt("Uses Have I Been Pwned with k-anonymity: only the first 5 characters of each password’s SHA-1 hash are sent, so your passwords never leave this computer. \(last.map { "Last checked \(timeAgo($0))." } ?? "")", 13, 400, pal.text3)
                        if !on { Txt("It needs the internet, so it stays off until you run it.", 13, 400, pal.text3) }
                    }
                    .frame(maxWidth: 62 * ("0" as NSString).size(withAttributes: [.font: Type.ns(13)]).width, alignment: .leading)
                    Btn(on ? "Check now" : "Turn on and check", .primary, .sm, loading: checking, disabled: r.totals.logins == 0, action: checkBreaches)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    SideTitle("What the audit checks")
                    Guide(items: [("Breached", "Passwords found in public leak lists. Only checked when you run a breach check."), ("Weak", "Short, common or predictable passwords that are quick to guess."),
                                  ("Reused", "The same password on more than one login. One leak exposes them all."), ("Old", "Not changed for longer than the limit you set in Settings.")])
                }
            }
        }
    }
}
/// The side column joins the main one below this content width.
let sideBySide: CGFloat = 980

private struct AuditRow: View {
    var item: AuditItem, picture: Bool, issues: [String], open: Bool
    var click: () -> Void, context: (CGPoint) -> Void
    @Environment(\.pal) private var pal
    @Environment(\.narrow) private var narrow
    private func label(_ i: String) -> String {
        switch i {
        case "breached": "In breaches \((item.breachCount ?? 0).formatted())×"
        case "reused": "Used \(item.reuseCount)×"
        case "outdated": "\(max(1, Int(item.ageDays / 30))) months old"
        default: StrengthWords.words[item.score]
        }
    }
    var body: some View {
        Press(label: item.title, radius: 0, ring: false, action: click) { s in
            let main = HStack(spacing: 12) {
                if picture { Monogram(title: item.title, icon: item.icon) }
                VStack(alignment: .leading, spacing: 0) { Txt(item.title, 14, 550, lines: 1); Txt(item.username.isEmpty ? item.url : item.username, 12.5, 400, pal.text3, lines: 1) }.frame(maxWidth: .infinity, alignment: .leading)
            }
            let badges = HStack(spacing: 5) { ForEach(issues, id: \.self) { i in Badge(text: label(i), tone: i == "breached" || i == "weak" && item.score <= 1 ? Badge.bad : i == "weak" ? Badge.warn : RGBA(0x737373)) } }
            Group { if narrow { VStack(alignment: .leading, spacing: 12) { main; if !issues.isEmpty { badges.padding(.leading, 48) } } } else { HStack(spacing: 12) { main; badges } } }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(s.fill(pal, open ? pal.hover : pal.subtle, open ? pal.hover : .clear).color)
                .overlay { if s.focus { Rectangle().strokeBorder(pal.text3.color, lineWidth: 2) } }
                .animation(Motion.reduced ? nil : .easeInOut(duration: 0.12), value: s.hover)
        }
        .onRightClick(context)
        .accessibilityValue(issues.map(label).joined(separator: ", "))
    }
}

private struct ReCheck: View {
    var loading: Bool
    var action: () -> Void
    @Environment(\.pal) private var pal
    var body: some View {
        Press(label: loading ? "Checking…" : "Re-check", scale: 0.97, action: action) { s in
            HStack(spacing: 6) {
                TimelineView(.animation(paused: !loading || Motion.reduced)) { t in Icon("RefreshCw", 14).rotationEffect(.degrees(loading && !Motion.reduced ? t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8 * 360 : 0)) }
                Txt(loading ? "Checking…" : "Re-check", 13, 550, lines: 1)
            }
            .foregroundStyle(pal.text.color).padding(.horizontal, 12).frame(height: 32).box(s.hover ? pal.subtle : pal.bg, border: s.hover ? pal.borderStrong : pal.border, radius: 8).animation(Motion.quick, value: s.hover)
        }.fixedSize()
    }
}
private struct Radar: View {
    var size: CGFloat
    var body: some View { TimelineView(.animation(paused: Motion.reduced)) { t in Icon("Radar", size).rotationEffect(.degrees(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6 * 360)) } }
}

/// Tick marks around the health score, lit one after another while the number counts up.
private struct Gauge: View {
    var value: Int
    @State private var start = Date()
    @State private var done = Motion.reduced
    @Environment(\.pal) private var pal
    private var tone: RGBA { value >= 80 ? pal.good : value >= 50 ? RGBA(0xd97706) : pal.danger }
    private func draw(_ ctx: GraphicsContext, _ box: CGSize, _ s: Double) {
        let k = box.width / 160, lit = Int((Double(value) / 100 * 44).rounded())
        for i in 0 ..< 44 {
            let degrees = -220 + 260 * Double(i) / 43
            let a = degrees * .pi / 180, on = i < lit, wait = on ? Double(i) * 0.014 : 0
            let x = Darwin.cos(a), y = Darwin.sin(a)
            var tick = Path()
            tick.move(to: CGPoint(x: (80 + x * 62) * k, y: (80 + y * 62) * k))
            tick.addLine(to: CGPoint(x: (80 + x * 74) * k, y: (80 + y * 74) * k))
            var c = ctx
            c.opacity = min(1, max(0, (s - wait) / 0.2))
            c.stroke(tick, with: .color((on ? tone : pal.borderStrong).color), style: StrokeStyle(lineWidth: 3 * k, lineCap: .round))
        }
    }
    var body: some View {
        TimelineView(.animation(paused: done)) { t in
            let s: Double = done ? 10 : t.date.timeIntervalSince(start)
            let share = bezier(min(1, max(0, s / 0.9)))
            let shown = Int((Double(value) * share).rounded())
            ZStack {
                Canvas { ctx, box in draw(ctx, box, s) }
                VStack(spacing: 4) { Txt("\(shown)", 36, 600, lh: 1, ls: -0.04, tabular: true).fixedSize(); Txt("HEALTH", 11, 500, pal.text4, ls: 0.06).fixedSize() }
            }
        }
        .frame(width: 136, height: 136)
        .onAppear { start = Date(); DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { done = true } }
        .accessibilityElement(children: .ignore).accessibilityLabel("Password health \(value) out of 100")
    }
    /// cubic-bezier(.2, 0, 0, 1)
    private func bezier(_ x: Double) -> Double {
        var t = x
        for _ in 0 ..< 8 { let u = 1 - t, f = 3 * u * u * t * 0.2 + t * t * t - x, d = 3 * u * u * 0.2 - 6 * u * t * 0.2 + 3 * t * t; if abs(d) < 1e-6 { break }; t -= f / d }
        return 3 * (1 - t) * t * t + t * t * t
    }
}

/// `flex-grow` shares with 3-point gaps.
struct Shares: Layout {
    var shares: [CGFloat], gap: CGFloat = 3, min: CGFloat = 6
    /// 0 to 1: how far the segments have grown.
    var grown: CGFloat = 1
    var animatableData: CGFloat { get { grown } set { grown = newValue } }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { CGSize(width: proposal.width ?? 100, height: 8) }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Flex-grow sums below 1 fill only that share of the row, so the bar grows from nothing.
        let total = shares.reduce(0, +) * grown, room = b.width - gap * CGFloat(shares.count - 1)
        var x = b.minX
        for (i, v) in subviews.enumerated() {
            let w = Swift.max(min, room * shares[i] * grown / Swift.max(1, total))
            v.place(at: CGPoint(x: x, y: b.minY), proposal: ProposedViewSize(width: w, height: 8))
            x += w + gap
        }
    }
}
private struct HealthBar: View {
    var items: [AuditItem]
    @State private var grown: CGFloat = Motion.reduced ? 1 : 0
    @Environment(\.pal) private var pal
    var body: some View {
        let kinds = ["healthy"] + issues.map(\.key)
        let counts = Dictionary(grouping: items) { i in issues.first { i.issues.contains($0.key) }?.key ?? "healthy" }.mapValues(\.count)
        let parts = kinds.filter { counts[$0] ?? 0 > 0 }
        Shares(shares: parts.map { CGFloat(counts[$0]!) }, grown: grown) {
            ForEach(parts, id: \.self) { k in Capsule(style: .circular).fill((issues.first { $0.key == k }?.seg ?? pal.good).color) }
        }
        .frame(height: 8)
        .onAppear { withAnimation(Motion.ease(0.7)) { grown = 1 } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.map { k in "\(counts[k]!) \(issues.first { $0.key == k }?.label.lowercased() ?? "healthy")" }.joined(separator: ", "))
    }
}

/// What the audit is doing, only when it takes longer than a moment.
private struct AuditLoading: View {
    var days: Double, breaches: Bool
    @State private var shown = false
    @Environment(\.pal) private var pal
    private var steps: [(String, String)] {
        let all = [("KeyRound", "Decrypting your logins"), ("Zap", "Rating how hard each password is to guess"), ("Copy", "Looking for passwords used more than once"), ("Clock3", "Finding passwords unchanged for \(ageText(days))")]
        return breaches ? all + [("Radar", "Reading results from your last breach check")] : all
    }
    var body: some View {
        ZStack {
            if shown {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) { Spinner(size: 16); Heading("Checking your passwords", 15) }
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(steps, id: \.0) { i, t in
                            HStack(spacing: 10) { Icon(i, 15).foregroundStyle(pal.text4.color); Txt(t, 13.5, 400, pal.text2) }
                        }
                    }.padding(.top, 16)
                    Txt("All of this happens on this computer. Nothing is sent anywhere.", 12.5, 400, pal.text3).padding(.top, 13).frame(maxWidth: .infinity, alignment: .leading).lineAbove(pal.border).padding(.top, 16)
                }
                .padding(.horizontal, 21).padding(.vertical, 19).frame(width: 380).box(pal.bg, border: pal.border, radius: 16).transition(.opacity)
            }
        }
        .task { try? await Task.sleep(for: .milliseconds(250)); withAnimation(Motion.quick) { shown = true } }
    }
}

// -------------------------------------------------------------- duplicates

/// Review exact copies of the same login and remove the extras. One copy of each always stays.
private struct DuplicatesDialog: View {
    var groups: [DuplicateGroup]
    var close: () -> Void
    var removed: (Int) -> Void
    @State private var remove: Set<String>
    @State private var busy = false
    @State private var error: String?
    @State private var menuAt: CGPoint?
    @State private var target: (group: DuplicateGroup, id: String)?
    @Environment(VaultModel.self) private var vault
    @Environment(\.pal) private var pal
    init(groups: [DuplicateGroup], close: @escaping () -> Void, removed: @escaping (Int) -> Void) {
        (self.groups, self.close, self.removed) = (groups, close, removed)
        // By default, remove every older copy that holds nothing the newest one lacks.
        _remove = State(initialValue: Set(groups.flatMap { $0.items.dropFirst().filter { !$0.extra }.map(\.id) }))
    }
    private func kept(_ g: DuplicateGroup) -> Int { g.items.filter { !remove.contains($0.id) }.count }
    private func toggle(_ id: String) { if remove.remove(id) == nil { remove.insert(id) } }

    var body: some View {
        Dialog("Duplicate logins", description: "Each group is one account saved more than once. Keep one copy and remove the rest. Removed copies go to Recently deleted.", onClose: close) {
            VStack(spacing: 12) {
                ForEach(groups, id: \.items[0].id) { g in
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Monogram(title: g.site, icon: "")
                            VStack(alignment: .leading, spacing: 0) { Txt(g.site, 14, 550, lines: 1); Txt(g.username.isEmpty ? "No username" : g.username, 12.5, 400, pal.text3) }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10).padding(.bottom, 1).lineBelow(pal.border)
                        VStack(spacing: 0) { ForEach(g.items) { row(g, $0) } }.padding(4)
                    }
                    .padding(1).box(.clear, border: pal.border, radius: 12)
                }
                if let error { FormError(error) }
            }
        } foot: {
            Btn("Cancel", action: close)
            Btn(remove.isEmpty ? "Remove" : "Remove \(plural(remove.count, "login"))", .danger, loading: busy, disabled: remove.isEmpty, action: confirm)
        }
        .contextMenu(at: $menuAt, "Actions for this copy", items: menu)
    }
    private func row(_ g: DuplicateGroup, _ i: DuplicateGroup.Item) -> some View {
        let going = remove.contains(i.id), last = !going && kept(g) == 1
        return Press(label: "Remove \(i.title), edited \(timeAgo(i.updatedAt))", disabled: last || busy, radius: 8, selected: going, action: { toggle(i.id) }) { s in
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4, style: .circular).fill((going ? pal.danger : pal.bg).color)
                    .overlay { RoundedRectangle(cornerRadius: 4, style: .circular).strokeBorder((going ? pal.danger : pal.borderStrong).color, lineWidth: 1) }
                    .overlay { if going { Icon("Check", 12, stroke: 3.2, color: RGBA(0xffffff)) } }.frame(width: 16, height: 16).opacity(last ? 0.5 : 1)
                Txt(Text(i.title).strikethrough(going), 13.5, 400, going ? pal.text3 : pal.text, lines: 1).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) { if i.extra { Badge(text: "Has unique details", tone: Badge.warn) }; Txt("\(going ? "Remove" : "Keep") · edited \(timeAgo(i.updatedAt))", 12.5, 400, pal.text4, lines: 1).fixedSize() }
            }
            .padding(.horizontal, 8).padding(.vertical, 6).frame(minHeight: 38)
            .box(s.fill(pal, pal.hover, menuAt != nil && target?.id == i.id ? pal.hover : .clear), radius: 8)
        }
        .onRightClick { if !busy { target = (g, i.id); menuAt = $0 } }
    }
    private func menu() -> [MenuItem] {
        guard let (g, id) = target else { return [] }
        return [
            MenuItem("Keep only this copy", icon: Glyph("Check", 15)) { for i in g.items { if i.id == id { remove.remove(i.id) } else { remove.insert(i.id) } } },
            remove.contains(id) ? MenuItem("Keep this copy", icon: Glyph("RotateCcw", 15)) { toggle(id) } : MenuItem("Remove this copy", icon: Glyph("Trash2", 15), danger: true, disabled: kept(g) == 1) { toggle(id) },
            MenuItem("Open item", icon: Glyph("PanelRightOpen", 15), separator: true) { close(); vault.openItem(id) },
        ]
    }
    private func confirm() {
        struct Reply: Decodable { var deleted: Int }
        busy = true
        error = nil
        Task {
            do { let r: Reply = try await Core.send("POST", "/entries/delete", ["ids": Array(remove)]); removed(r.deleted) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

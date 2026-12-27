import AppKit
import SwiftUI

/// The whole window: the current screen, then toasts, the question dialog, the update card and tooltips.
public struct RootView: View {
    @State private var app = AppModel.shared
    public init() {}
    public var body: some View {
        Themed {
            ZStack {
                Backing()
                ZStack {
                    switch app.screen {
                    case .blank: Color.clear
                    case .failed(let message): ErrorScreen(detail: message) { app.retry() }
                    case .storage(let g):
                        StorageUnavailable(storage: app.status!.storage) { NotificationCenter.default.post(name: Core.onLocked, object: nil) }
                            .id("storage\(g)").transition(.opacity)
                    case .lock(let id):
                        LockScreen(status: app.status!, onUnlocked: { app.set($0) }, onStorageChanged: { NotificationCenter.default.post(name: Core.onLocked, object: nil) })
                            .id(id)
                            .transition(.asymmetric(insertion: .opacity.animation(Motion.fade(app.generation > 0 ? 0.35 : 0.2)), removal: .opacity.animation(Motion.fade(0.28))))
                            .zIndex(app.status?.unlocked == true ? 0 : 1)
                    case .vault(let g):
                        if let vault = app.vault {
                            VaultShell(vault: vault).id("vault\(g)")
                                // Stays put under the lock screen as that fades in, instead of flashing to blank.
                                .transition(.asymmetric(insertion: .opacity.animation(Motion.fade(0.2)), removal: .opacity.animation(.linear(duration: 0.05).delay(0.35))))
                        }
                    }
                }
                .animation(Motion.fade(0.15), value: app.screen)
                .layerHost()
                .environment(app)
                QuestionLayer().environment(app)
                VStack(alignment: .trailing, spacing: 8) {
                    ToastStack().environment(app)
                    UpdateCard(updates: app.updates)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                TipLayer()
            }
        }
        .ignoresSafeArea()
        #if KEYS_AUDIT
        .modifier(AuditGestures())
        #endif
    }
}
#if KEYS_AUDIT
/// Drags work although the app being checked is never the active one.
private struct AuditGestures: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.allowsWindowActivationEvents(true) } else { content }
    }
}
#endif

private struct Backing: View {
    @Environment(\.pal) private var pal
    var body: some View { pal.bg.color }
}

private struct QuestionLayer: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        Color.clear.allowsHitTesting(false)
            .layer(app.asking) { _ in
                Held(app.question) { q in
                    Dialog(q.title, description: q.body, width: 420, hideClose: true, onClose: { app.answer(false) }) { EmptyView() } foot: {
                        Btn("Cancel", .outline, auto: true) { app.answer(false) }
                        Btn(q.confirm, q.danger ? .danger : .primary, icon: q.danger ? Glyph("Trash2", 15) : nil) { app.answer(true) }
                    }
                }
            }
            .layerHost()
    }
}

private struct ToastStack: View {
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(app.toasts.suffix(3)) { t in
                ToastCard(toast: t).transition(Motion.reduced ? .opacity : .offset(x: 16).combined(with: .opacity))
            }
        }
        .frame(maxWidth: 380, alignment: .trailing)
        .animation(Motion.fade(0.18), value: app.toasts)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Notifications")
    }
}

/// One message. Those with a button can be hovered, which holds them, and swiped away to the right or down.
private struct ToastCard: View {
    var toast: Toast
    @State private var hover = false
    @State private var offset = CGSize.zero
    @State private var across: Bool?
    @State private var most: CGFloat = 0
    @State private var cancelled = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    var body: some View {
        let ink = toast.error ? RGBA(0xffffff) : pal.tooltipText
        HStack(spacing: 9) {
            Icon(toast.error ? "CircleAlert" : "CircleCheck", 16).opacity(0.85)
            Txt(toast.text, 13.5, 500, ink)
            if let action = toast.action {
                Press(label: action, key: "toast", radius: 8, keys: { k in
                    guard k.key == "Escape" else { return false }
                    app.dismiss(toast)
                    return true
                }, action: { app.dismiss(toast); toast.run?() }) { s in
                    Txt(action, 13.5, 600, ink, lines: 1).fixedSize().padding(.horizontal, 10).padding(.vertical, 4).box(ink.alpha(s.down ? 0.32 : s.hover ? 0.24 : 0.16), radius: 8)
                        .onChange(of: s.focus) { _, on in app.holdToasts(.keyboard, on) }
                }
            }
        }
        .foregroundStyle(ink.color)
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 14))
        .box(toast.error ? pal.danger : pal.tooltipBg, radius: 12, shadow: pal.shadowLG)
        .hover($hover)
        .onChange(of: hover) { _, on in app.holdToasts(.pointer, on) }
        .offset(offset)
        .gesture(swipe)
        .allowsHitTesting(toast.action != nil)
        .accessibilityElement(children: .contain)
    }
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { g in
                let d = g.translation, side = across ?? (abs(d.width) > abs(d.height)), along = side ? d.width : d.height
                across = side
                most = max(most, along)
                // Going back more than a little changes one's mind.
                if along > 40, along >= most { cancelled = false } else if most - along >= 10 { cancelled = true }
                // The other way resists.
                let v = along > 0 ? along : -sqrt(-along)
                offset = side ? CGSize(width: v, height: 0) : CGSize(width: 0, height: v)
            }
            .onEnded { g in
                // A flick counts for where it was going, and the message leaves that way.
                let side = across == true, going = side ? g.predictedEndTranslation.width : g.predictedEndTranslation.height
                let gone = !cancelled && max(side ? offset.width : offset.height, going) > 40
                withAnimation(Motion.fade(0.18)) { offset = !gone ? .zero : side ? CGSize(width: max(offset.width, going), height: 0) : CGSize(width: 0, height: max(offset.height, going)) }
                (across, most, cancelled) = (nil, 0, false)
                if gone { app.dismiss(toast) }
            }
    }
}

/// Bottom-right card once an update is downloaded.
private struct UpdateCard: View {
    var updates: Updates
    @Environment(\.pal) private var pal
    var body: some View {
        let s = updates.status
        let installing = s?.state == "installing"
        let shown = s != nil && ((s?.state == "ready" && s?.dismissed != true) || installing || !updates.error.isEmpty)
        ZStack {
            if shown {
                VStack(alignment: .leading, spacing: 2) {
                    Heading("Keys \(s?.version ?? "")", 15, ls: -0.01)
                    Txt(!updates.error.isEmpty ? updates.error : installing ? "Restarting…" : s?.error ?? "Ready to install.", 13.5, 400, pal.text3)
                    if !installing {
                        HStack(spacing: 8) {
                            button("Skip", "skip"); button("Later", "later"); button("Restart", "install", primary: true)
                        }
                        .padding(.top, 14)
                    }
                }
                .padding(EdgeInsets(top: 19, leading: 19, bottom: 17, trailing: 19))
                .frame(width: 320, alignment: .leading)
                .box(pal.subtle, border: pal.border, radius: 16, shadow: pal.shadowLG)
                .transition(Motion.reduced ? .opacity : .offset(y: 8).combined(with: .opacity))
                .accessibilityElement(children: .contain).accessibilityLabel("Update available")
            }
        }
        .animation(Motion.fade(0.22), value: shown)
    }
    private func button(_ title: String, _ action: String, primary: Bool = false) -> some View {
        Press(label: title, scale: 0.97, radius: 9, action: { updates.run(action) }) { s in
            Txt(title, 13.5, 500, primary ? pal.onPrimary : pal.text, lines: 1).frame(maxWidth: .infinity).frame(height: 36)
                .box(primary ? (s.hover ? pal.primaryHover : pal.primary) : s.hover ? pal.active : pal.muted, radius: 9)
                .animation(Motion.quick, value: s.hover)
        }
    }
}

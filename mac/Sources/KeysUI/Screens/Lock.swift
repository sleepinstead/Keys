import SwiftUI

/// The lock screen's column: 420 wide, `zoom: 1.15`, 5vh above the middle.
struct LockPage<Content: View>: View {
    @ViewBuilder var content: (CGFloat) -> Content
    @Environment(\.pal) private var pal
    @Environment(\.windowSize) private var win
    var body: some View {
        let z: CGFloat = 1.15
        ScrollView(.vertical) {
            content(z)
                .padding(EdgeInsets(top: 52 * z, leading: 28 * z, bottom: 22 * z, trailing: 28 * z))
                .frame(width: min(420 * z, win.width - 32))
                .offset(y: -0.05 * win.height)
                .frame(maxWidth: .infinity, minHeight: win.height - 48)
                .padding(.vertical, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(pal.bg.color)
    }
}

struct CredentialChoice: Equatable { var type = "password"; var pinLength = 6 }

struct LockScreen: View {
    var status: VaultStatus
    var onUnlocked: (VaultStatus) -> Void
    var onStorageChanged: () -> Void

    @State private var choice = CredentialChoice()
    @State private var storageMode: StorageMode?
    @State private var recovering = false
    /// Set while the Touch ID sensor is listening.
    @State private var touching: TouchID.Wait?
    /// Why Touch ID turned itself off, until Keys is unlocked another way.
    @State private var touchNote: String?
    /// Touch ID was asked for before it's set up: the password that unlocks now turns it on.
    @State private var enrolling = false
    /// With Touch ID on, the password or PIN waits behind a link.
    @State private var typing = false
    @State private var step = 0
    @State private var quick: PinStatus?
    @State private var usePin: Bool
    @State private var password = ""
    @State private var confirm = ""
    @State private var digits = ""
    @State private var digitsAgain = ""
    @State private var show = false
    @State private var suggested: String?
    @State private var busy = false
    @State private var failed = false
    @State private var declined = false
    @State private var declining: Task<Void, Never>?
    @State private var verified = false
    @State private var error: String?
    @State private var capsLock = NSEvent.modifierFlags.contains(.capsLock)
    @State private var lockoutUntil: Double?
    @State private var now = nowMs()
    @State private var shake: CGFloat = 0
    @State private var strength = StrengthRater()
    @State private var arrived = false
    @Environment(AppModel.self) private var app
    @Environment(\.pal) private var pal
    @Environment(\.windowSize) private var win

    init(status: VaultStatus, onUnlocked: @escaping (VaultStatus) -> Void, onStorageChanged: @escaping () -> Void) {
        (self.status, self.onUnlocked, self.onStorageChanged) = (status, onUnlocked, onStorageChanged)
        _quick = State(initialValue: status.pin)
        _usePin = State(initialValue: status.initialized && status.credential.type == "password" && status.pin?.available == true)
        _lockoutUntil = State(initialValue: status.lockoutUntil)
    }

    private var creating: Bool { !status.initialized }
    private var pinVault: Int? { status.credential.isPin ? status.credential.length ?? 6 : nil }
    private var kind: String { creating ? choice.type : usePin && quick?.available == true ? "pin" : status.credential.type }
    private var byTouch: Bool { app.touchOn && !typing && !creating && kind != "none" }
    private var secretName: String { kind == "pin" ? "PIN" : "password" }
    private var otpLength: Int { creating ? choice.pinLength : pinVault ?? quick?.length ?? 6 }
    private var wait: Int { lockoutUntil.map { max(0, Int((($0 - now) / 1000).rounded(.up))) } ?? 0 }
    private var matches: Bool { !confirm.isEmpty && confirm == password }
    private var pinComplete: Bool { digits.count == otpLength }
    private var pinWeak: Bool { weakPin(digits, otpLength) }
    private var pinMatches: Bool { pinComplete && digitsAgain == digits }
    private var canCreate: Bool {
        switch kind {
        case "none": true
        case "pin": pinComplete && pinMatches && !pinWeak
        default: (strength.result?.score ?? 0) >= 3 && password.count >= 10 && matches
        }
    }
    private var canSubmit: Bool { !busy && !verified && wait == 0 && (creating ? canCreate : kind == "none" || !password.isEmpty) }
    private var locked: Bool { busy || verified }
    private var dial: DialState { verified ? .success : busy ? .busy : declined ? .error : creating && canCreate ? .ready : .idle }
    private var turns: Int { kind == "pin" ? (digits.count + digitsAgain.count) * 5 : password.count + confirm.count }
    private var lede: String {
        if kind == "none" { return "Unlock to open your vault." }
        if enrolling { return "Enter your \(secretName) to set it up." }
        if byTouch { return "Use Touch ID to unlock." }
        if let touchNote { return "\(touchNote). Enter your \(secretName) to unlock." }
        if kind == "pin" { return "Enter your \(otpLength)-digit PIN to unlock." }
        return quick.map { !$0.available } == true ? "Enter your master password. PIN unlock comes back once you’ve used it." : "Enter your master password to unlock."
    }

    var body: some View {
        Group { if creating { onboarding } else { card } }
            // Unlocked: it only fades out now, over a vault that already takes clicks.
            .allowsHitTesting(!verified)
            .layer(storageMode != nil) { _ in
                Held(storageMode) { StorageDialog(mode: $0, storage: status.storage, credential: status.initialized ? status.credential : nil, onClose: { storageMode = nil }, onDone: { _ in storageMode = nil; onStorageChanged() }) }
            }
            .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
                if lockoutUntil != nil { now = nowMs() }
                let caps = NSEvent.modifierFlags.contains(.capsLock)
                if caps != capsLock { capsLock = caps }
            }
            .onChange(of: password) { _, v in if creating { strength.rate(v) } }
    }

    // ---- unlocking

    private var card: some View {
        LockPage { z in
            VStack(spacing: 0) {
                Dial(turns: turns, state: dial, size: (win.height <= 760 ? 140 : 176) * z, iconScale: z, zoom: z, touch: touching).padding(.bottom, (win.height <= 760 ? 14 : 20) * z)
                Txt("Keys is locked", 24 * z, 650, lh: 1.2, ls: -0.025, align: .center).accessibilityAddTraits(.isHeader)
                Txt(lede, 14.5 * z, 400, pal.text3, lh: 1.5, align: .center).frame(maxWidth: Lede.width(z)).padding(.top, 6 * z)
                if !byTouch { form(z).padding(.top, 22 * z) }
                statusLine(z, .center)
                if status.autoUnlock {
                    TextBtn("Open without a \(status.credential.name)", icon: Glyph("LockOpen", 14 * z, 2 * z), size: 13 * z, disabled: locked || wait > 0) { attempt { try await Core.send("POST", "/unlock/auto") } }
                        .padding(.top, 2 * z + 4 * z).padding(.bottom, 4 * z)
                }
                if app.touchAvailable, !enrolling, kind != "none", !byTouch || touching == nil {
                    TextBtn("Use Touch ID", icon: Glyph("Fingerprint", 14 * z, 2 * z), size: 13 * z, disabled: locked) {
                        if app.touchOn { typing = false; error = nil; touch() } else { enrolling = true; usePin = false; focusControl(pinVault != nil ? "pin" : "master") }
                    }
                    .padding(.top, 2 * z + 4 * z).padding(.bottom, 4 * z)
                }
                if byTouch {
                    TextBtn("Use \(secretName) instead", icon: Glyph(kind == "pin" ? "Grid3x3" : "KeyRound", 14 * z, 2 * z), size: 13 * z, disabled: locked) {
                        error = nil
                        typing = true
                        DispatchQueue.main.async { focusControl(kind == "pin" ? "pin" : "master") }
                    }
                    .padding(.top, 2 * z + 4 * z).padding(.bottom, 4 * z)
                }
                if !byTouch, status.credential.type == "password", quick?.available == true {
                    TextBtn(usePin ? "Use master password instead" : "Use PIN instead", icon: Glyph(usePin ? "KeyRound" : "Grid3x3", 14 * z, 2 * z), size: 13 * z, disabled: locked) {
                        error = nil; digits = ""; usePin.toggle()
                    }
                    .padding(.top, 2 * z + 4 * z).padding(.bottom, 4 * z)
                }
                if !byTouch, status.recoveryKit, !status.credential.isNone {
                    TextBtn("Forgot your \(status.credential.isPin ? "PIN" : "password")?", icon: Glyph("LifeBuoy", 14 * z, 2 * z), size: 13 * z, disabled: locked) { recovering = true }
                        .padding(.top, 2 * z + 4 * z).padding(.bottom, 4 * z)
                }
            }
            .modifier(Shake(n: shake, stops: [(0, 0), (0.2, -6), (0.4, 6), (0.6, -4), (0.8, 4), (1, 0)]))
            .opacity(arrived ? 1 : 0).scaleEffect(arrived || byTouch ? 1 : 0.97).offset(y: arrived ? 0 : 6)
        }
        .onAppear { withAnimation(Motion.smooth) { arrived = true } }
        // The sensor listens whenever the lock screen is in front: nothing pops up, so there's nothing to ask for.
        .onChange(of: app.touchOn, initial: true) { _, on in if on { touch() } else { stopTouch() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in touch() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { n in if (n.object as? NSWindow)?.occlusionState.contains(.visible) == true { touch() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stopTouch() }
        .onChange(of: recovering) { _, on in if on { stopTouch() } else { touch() } }
        .onDisappear { stopTouch() }
        .layer(recovering) { _ in
            RecoveryDialog(close: { recovering = false }) { next in
                recovering = false
                attempt { next }
                app.toast("Your new master password is set. Make a new emergency kit in Settings.")
            }
        }
        .autoFocus()
    }

    private func submitButton(_ title: String, _ z: CGFloat, off: Bool) -> some View {
        Btn(title, .primary, .lg, loading: busy, disabled: off, block: true, auto: kind == "none", key: "submit", radius: 12 * z, height: 44 * z, padding: 14 * z, font: 14.5 * z, action: submit)
    }

    @ViewBuilder private func form(_ z: CGFloat) -> some View {
        if kind == "none" {
            submitButton(creating ? "Create vault without a password or PIN" : "Unlock", z, off: !canSubmit)
        } else if kind == "pin", !creating {
            DigitField("\(otpLength)-digit PIN", length: otpLength, value: Binding { digits } set: { digits = $0; failed = false; error = nil }, invalid: failed && digits.isEmpty, success: verified,
                       disabled: locked || wait > 0, auto: true, zoom: z, key: "pin", onComplete: { v in
                attempt({ try await unlocking(pinVault != nil ? v : nil, "POST", pinVault != nil ? "/unlock" : "/unlock/pin", pinVault != nil ? ["password": v] : ["pin": v]) }) { digits = "" }
            })
            .id("pin\(otpLength)")
        } else if kind == "pin" {
            VStack(spacing: 14) {
                VStack(spacing: 7) {
                    HStack {
                        Txt("PIN", 13, 550)
                        Spacer(minLength: 0)
                        TextBtn(show ? "Hide" : "Show", icon: Glyph(show ? "EyeOff" : "Eye", 14)) { show.toggle() }
                    }
                    DigitField("New \(otpLength)-digit PIN", length: otpLength, value: Binding { digits } set: { digits = $0; if $0.count < otpLength { digitsAgain = "" } }, masked: !show, invalid: pinWeak,
                               disabled: locked, auto: true, key: "setup-pin", onSubmit: submit) { _ in if !pinWeak { focusControl("setup-pin-again") } }
                }
                VStack(alignment: .leading, spacing: 7) {
                    Txt("Confirm PIN", 13, 550)
                    DigitField("Confirm PIN", length: otpLength, value: $digitsAgain, masked: !show, invalid: digitsAgain.count == otpLength && !pinMatches, success: pinMatches,
                               disabled: locked || !pinComplete || pinWeak, key: "setup-pin-again", onSubmit: submit)
                }
                VStack(alignment: .leading, spacing: 6) {
                    CheckLine(text: pinWeak ? "Too easy to guess: avoid patterns, repeats and years" : "Not an obvious one like 1234, 0000 or a year", ok: pinComplete && !pinWeak, bad: pinWeak)
                    CheckLine(text: "Both entries match", ok: pinMatches)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                submitButton("Set up", z, off: !canCreate || locked)
            }
            .id("pin\(otpLength)")
        } else {
            VStack(spacing: 14 * z) {
                Input("Master password", text: Binding { password } set: { password = $0; suggested = nil; failed = false; error = nil }, placeholder: "Master password", size: .lg, secure: !show, mono: show,
                      invalid: failed, success: verified, disabled: locked, auto: true, lead: Glyph("Lock", 17 * z),
                      trail: AnyView(IconBtn(show ? "Hide" : "Show", Glyph(show ? "EyeOff" : "Eye", 17 * z, 2 * z), size: 32 * z, radius: 8 * z) { show.toggle() }), key: "master", zoom: z, onSubmit: submit)
                if creating {
                    VStack(spacing: 0) {
                    Reveal(suggested != nil) {
                        (Text(verbatim: suggested ?? "").font(Font(Type.ns(12.5, mono: true) as CTFont)).foregroundColor(pal.text.color) + Text(verbatim: " Write it down before you continue."))
                            .font(Font(Type.ns(12) as CTFont)).foregroundStyle(pal.text3.color).lineSpacing(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4).padding(.bottom, 14)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        StrengthMeter(result: password.isEmpty ? nil : strength.result)
                        TextBtn(suggested != nil ? "Suggest another" : "Suggest one", icon: Glyph("Sparkles", 14), disabled: locked, action: suggest).padding(.top, 1)
                    }
                    }
                    Input("Confirm", text: $confirm, placeholder: "Confirm master password", size: .lg, secure: !show, mono: show, disabled: locked, lead: Glyph("Lock", 17),
                          trail: matches ? AnyView(Icon("Check", 16, stroke: 2.6, color: RGBA(0xffffff)).frame(width: 22, height: 22).background(Circle().fill(pal.good.color)).padding(.trailing, 5).accessibilityLabel("Entries match")) : nil,
                          onSubmit: submit)
                    VStack(alignment: .leading, spacing: 6) {
                        CheckLine(text: "At least 10 characters", ok: password.count >= 10)
                        CheckLine(text: "Rated Strong or better", ok: (strength.result?.score ?? 0) >= 3)
                        CheckLine(text: "Both entries match", ok: matches)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                submitButton(creating ? "Set up" : "Unlock", z, off: !canSubmit)
            }
        }
    }

    @ViewBuilder private func statusLine(_ z: CGFloat, _ align: Alignment) -> some View {
        let quiet = kind == "pin" && wait == 0 && !byTouch
        let (id, text): (String, String) = verified ? ("ok", creating ? "All set" : "Unlocked") : error.map { ("e-" + $0, $0) }
            ?? (wait > 0 ? ("wait", "Too many attempts. Try again in \(wait)s.") : capsLock && kind == "password" && !byTouch ? ("caps", "Caps Lock is on") : ("", ""))
        Swap(id, alignment: align) {
            HStack(spacing: 6 * z) {
                if verified { Icon("Check", 14 * z, stroke: 2.6 * z).foregroundStyle(pal.goodText.color) }
                Txt(text, 13 * z, verified ? 550 : id == "caps" ? 400 : 500, verified ? pal.goodText : id == "caps" ? pal.text3 : pal.dangerText, lines: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: align)
        .frame(height: quiet ? 0 : 20 * z)
        .opacity(quiet ? 0 : 1)
        .padding(.top, creating ? 10 * z : quiet ? 0 : 12 * z)
        .onChange(of: id) { _, _ in if !text.isEmpty { AccessibilityNotification.Announcement(text).post() } }
    }

    // ---- actions

    private func attempt(_ run: @escaping () async throws -> VaultStatus, _ after: (() -> Void)? = nil) {
        guard !busy, !verified, wait == 0 else { return }
        error = nil
        busy = true
        stopTouch()
        Task {
            do {
                let next = try await run()
                busy = false
                verified = true
                // The dial swings open before the vault appears.
                try? await Task.sleep(for: .milliseconds(750))
                onUnlocked(next)
            } catch {
                after?()
                await fail(error)
            }
        }
    }

    private func unlocking(_ secret: String?, _ method: String, _ path: String, _ body: [String: Any]) async throws -> VaultStatus {
        let next: VaultStatus = try await Core.send(method, path, body)
        if enrolling, let secret {
            do { try await TouchID.turnOn(secret); app.refreshTouch(); app.toast("Touch ID now unlocks Keys") } catch { app.toast(error.localizedDescription) }
        }
        return next
    }

    private func touch() { touch(tries: 3) }
    private func touch(tries: Int) {
        guard let id = app.touchID, app.touchOn, TouchID.listening, kind != "none", touching == nil, !locked, !recovering else { return }
        let wait = TouchID.Wait()
        touching = wait
        Task {
            var next: VaultStatus?
            do { next = try await TouchID.unlock(id, wait) } catch {
                guard touching === wait else { return }
                if (error as? APIError)?.code == TouchID.stale { return touchFailed(error.localizedDescription) }
                self.error = error.localizedDescription
            }
            guard touching === wait else { return }
            if let next {
                // Apple's own confirmation plays in the dial before the vault appears.
                error = nil
                verified = true
                try? await Task.sleep(for: .milliseconds(1100))
                return onUnlocked(next)
            }
            touching = nil
            // The system calls it off while anything covers the mark, like the vault still fading out over a fresh lock screen.
            if tries > 1, error == nil { try? await Task.sleep(for: .milliseconds(400)); touch(tries: tries - 1) }
        }
    }
    /// Asking for a finger that can't open Keys would never end: switch it off, and ask for the password or PIN.
    private func touchFailed(_ why: String) {
        stopTouch()
        app.turnTouchOff()
        touchNote = why
        AccessibilityNotification.Announcement(lede).post()
        DispatchQueue.main.async { focusControl(kind == "pin" ? "pin" : "master") }
    }
    private func stopTouch() { touching?.cancel(); touching = nil }

    private func fail(_ e: Error) async {
        busy = false
        failed = true
        declined = true
        error = e.localizedDescription
        declining?.cancel()
        declining = Task { try? await Task.sleep(for: .milliseconds(1200)); if !Task.isCancelled { declined = false } }
        // The PIN row shivers on its own; shaking the card too makes the two fight.
        if kind != "pin", !Motion.reduced { withAnimation(.linear(duration: 0.32)) { shake += 1 } }
        if let s: VaultStatus = try? await Core.get("/status") {
            now = nowMs()
            lockoutUntil = s.lockoutUntil
            quick = s.pin
            if usePin, s.pin?.available != true { usePin = false }
            if wait == 0 { touch() }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        if creating {
            let value = kind == "pin" ? digits : password, type = kind
            attempt({ try await Core.send("POST", "/setup", ["password": value, "type": type]) }) { digits = ""; digitsAgain = "" }
        } else {
            let value = password
            attempt({ try await unlocking(value, "POST", "/unlock", ["password": value]) }) { focusControl("master"); DispatchQueue.main.async { FocusCenter.shared.selectAll() } }
        }
    }

    private func suggest() {
        guard let phrase = try? GeneratorOptions(mode: "passphrase", words: 5, separator: "-", capitalize: true, includeNumber: true).generate() else { return }
        password = phrase
        confirm = phrase
        suggested = phrase
    }

    private func choose(_ c: CredentialChoice) {
        choice = c
        password = ""; confirm = ""; digits = ""; digitsAgain = ""
        suggested = nil
        error = nil
    }

    private func go(_ n: Int) {
        error = nil
        if n < 2 { choose(choice) }
        FocusCenter.shared.blur()
        withAnimation(Motion.ease(0.28)) { step = n }
    }

    // ---- first run

    @ViewBuilder private var onboarding: some View {
        let narrow = win.width <= 860
        let layout = narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Stage(step: step, turns: turns, state: dial)
                .frame(width: narrow ? win.width : win.width * 1.05 / 2.05, height: narrow ? 230 : win.height)
            GeometryReader { geo in
                ScrollView(.vertical) {
                    ZStack {
                        Group {
                            switch step {
                            case 0: welcome
                            case 1: options
                            default: create
                            }
                        }
                        .frame(width: min(460, geo.size.width - (narrow ? 32 : 48)))
                        .id(step)
                        .transition(Motion.reduced ? .identity : .asymmetric(insertion: .offset(y: 10).combined(with: .opacity).animation(Motion.ease(0.28)?.delay(0.12)), removal: .offset(y: -6).combined(with: .opacity).animation(Motion.ease(0.12))))
                    }
                    .frame(maxWidth: .infinity, minHeight: geo.size.height - (narrow ? 56 : 96))
                    .padding(.vertical, narrow ? 28 : 48)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(pal.bg.color)
    }

    private func eyebrow(_ s: String, _ n: Int) -> some View {
        HStack(spacing: 10) { StepProgress(step: n); Txt(s, 13, 500, pal.text3) }
    }
    private func title(_ s: String) -> some View {
        BalancedTitle(text: s, size: win.width <= 860 ? 26 : 32, width: min(460, win.width <= 860 ? win.width - 32 : win.width / 2.05 - 48))
            .padding(.top, 8)
    }
    private func point(_ icon: String, _ head: String, @ViewBuilder _ text: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 14) {
            TileIcon(Glyph(icon, 17))
            VStack(alignment: .leading, spacing: 2) { Txt(head, 14.5, 600, lh: 1.5); text() }.padding(.top, 1)
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            eyebrow("Welcome to Keys", 0)
            title("Your passwords, kept on this computer.")
            Txt("Keys keeps your logins, notes and codes safe in one encrypted file. Setup takes a minute.", 15, 400, pal.text3, lh: 1.55).padding(.top, 12)
            VStack(alignment: .leading, spacing: 18) {
                point("Lock", "Encrypted before it’s saved") { Txt("You can protect your vault with a password or PIN.", 13.5, 400, pal.text3, lh: 1.5) }
                point("HardDrive", "One file you control") {
                    HStack(spacing: 0) {
                        Txt(Text(verbatim: "Saved as ") + Text(verbatim: status.storage.fileName).font(Font(Type.ns(12.5, mono: true) as CTFont)).foregroundColor(pal.text2.color) + Text(verbatim: ". "), 13.5, 400, pal.text3, lh: 1.5, lines: 1)
                        Press(label: "Use a different file", radius: 4, action: { storageMode = .connect }) { s in
                            Txt(Text(verbatim: "Use a different file").underline(true, color: (s.hover || s.down ? pal.text : pal.borderStrong).color), 13.5, 500, lh: 1.5, lines: 1)
                        }
                    }
                }
                point("CloudOff", "No account, no cloud") { Txt("Your vault never leaves this computer. Website icons are downloaded from each site (you can turn that off in Settings).", 13.5, 400, pal.text3, lh: 1.5) }
            }
            .padding(.top, 32)
            Btn("Get started", .primary, .lg, iconRight: Glyph("ArrowRight"), auto: true) { go(1) }.padding(.top, 36)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .autoFocus()
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            eyebrow("Choose how to unlock", 1)
            title("How will you unlock Keys?")
            let four = choice.pinLength == 4
            let all: [(String, String, String, String, RGBA, String)] = [
                ("password", "Asterisk", "Password", "Strongest", Badge.good, "10 or more characters. Best if you keep anything important here."),
                ("pin", "Hash", "PIN", four && choice.type == "pin" ? "Weakest" : "Weaker", four && choice.type == "pin" ? Badge.bad : Badge.warn, "Quick to type. Anyone with a copy of your file could guess it within \(four ? "hours" : "days")."),
                ("none", "LockOpen", "No password or PIN", "Unprotected", Badge.bad, "Anyone with access to Keys or a copy of this database can open it."),
            ]
            VStack(spacing: 10) {
                ForEach(Array(all.enumerated()), id: \.offset) { i, o in
                    let on = choice.type == o.0
                    Press(label: o.2, key: "unlock:\(i)", radius: 16, tabStop: on, selected: on, keys: { k in
                        guard let by = ["ArrowDown": 1, "ArrowRight": 1, "ArrowUp": -1, "ArrowLeft": -1][k.key] else { return false }
                        let n = (i + by + 3) % 3
                        choose(CredentialChoice(type: all[n].0, pinLength: choice.pinLength))
                        focusControl("unlock:\(n)", visible: true)
                        return true
                    }, action: { choose(CredentialChoice(type: o.0, pinLength: choice.pinLength)) }) { s in
                        HStack(spacing: 14) {
                            TileIcon(Glyph(o.1, 18))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) { Txt(o.2, 15, 600); Badge(text: o.3, tone: o.4) }
                                Txt(o.5, 13, 400, pal.text3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Circle().strokeBorder((on ? pal.text : pal.borderStrong).color, lineWidth: on ? 5 : 1.5).frame(width: 18, height: 18)
                        }
                        .padding(.horizontal, 17).padding(.vertical, 15)
                        .box(s.fill(pal, pal.subtle, on ? pal.subtle : pal.bg), border: on ? pal.text : pal.border, radius: 16)
                        .animation(Motion.reduced ? nil : .easeInOut(duration: 0.15), value: on)
                    }
                }
            }
            .padding(.top, 28)
            Reveal(choice.type == "pin") {
                HStack(spacing: 12) {
                    Txt("PIN length", 13, 550)
                    Spacer(minLength: 0)
                    Segmented("PIN length", [(6, "6 digits"), (4, "4 digits")], value: choice.pinLength, small: true) { choose(CredentialChoice(type: "pin", pinLength: $0)) }
                }
                .padding(EdgeInsets(top: 14, leading: 4, bottom: 0, trailing: 4))
            }
            HStack {
                Btn("Back", .ghost, .lg, icon: Glyph("ArrowLeft")) { go(0) }
                Spacer(minLength: 10)
                Btn("Continue", .primary, .lg, iconRight: Glyph("ArrowRight")) { go(2) }
            }
            .padding(.top, 36)
        }
    }

    private var create: some View {
        let pin = choice.type == "pin", none = choice.type == "none"
        return VStack(alignment: .leading, spacing: 0) {
            eyebrow("Create it", 2)
            title(none ? "Create your vault" : pin ? "Create a \(choice.pinLength)-digit PIN" : "Create your master password")
            Txt(none ? "Anyone with access to Keys or a copy of this database can open it." : pin ? "Avoid anything obvious like 1234, repeats or a year."
                : "Make it long and memorable, or let Keys suggest one. Write it down somewhere safe.", 15, 400, pal.text3, lh: 1.55).padding(.top, 12)
            form(1).padding(.top, 24)
            statusLine(1, .leading)
            Btn("Back", .ghost, icon: Glyph("ArrowLeft"), disabled: locked) { go(1) }.padding(.top, 6)
        }
        .modifier(Shake(n: shake, stops: [(0, 0), (0.2, -6), (0.4, 6), (0.6, -4), (0.8, 4), (1, 0)]))
        .autoFocus(after: 0.16)
    }
}

/// `text-wrap: balance`: as narrow as it goes without needing another line. Each line is its own text,
/// since the CSS line height is tighter than SwiftUI sets lines by itself.
private struct BalancedTitle: View {
    var text: String, size: CGFloat, width: CGFloat

    private var lines: [String] {
        let font = Type.ns(size, 650)
        func fit(_ max: CGFloat) -> [String] {
            var out: [String] = []
            for word in text.split(separator: " ") {
                let next = out.last.map { $0 + " " + word } ?? String(word)
                if !out.isEmpty, (next as NSString).size(withAttributes: [.font: font, .kern: -0.03 * size]).width <= max { out[out.count - 1] = next } else { out.append(String(word)) }
            }
            return out
        }
        var best = fit(width), w = width
        while w > 40 { w -= 2; let l = fit(w); if l.count > best.count { break }; best = l }
        return best
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { ForEach(Array(lines.enumerated()), id: \.offset) { Txt($1, size, 650, lh: 1.15, ls: -0.03, lines: 1) } }
            .accessibilityElement(children: .ignore).accessibilityLabel(text).accessibilityAddTraits(.isHeader)
    }
}

/// Three segments: done ones full, the current one filling in.
private struct StepProgress: View {
    var step: Int
    @State private var filled = false
    @Environment(\.pal) private var pal
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0 ..< 3, id: \.self) { i in
                Capsule().fill(pal.borderStrong.color).frame(width: 22, height: 4)
                    .overlay(alignment: .leading) { Capsule().fill(pal.text.color).frame(width: 22).scaleEffect(x: i < step || (i == step && filled) ? 1 : 0, anchor: .leading) }
                    .clipShape(Capsule())
            }
        }
        .onAppear { withAnimation(Motion.ease(0.6)?.delay(0.15)) { filled = true } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup progress")
        .accessibilityValue("Step \(step + 1) of 3")
    }
}

/// Keys' own dial, large: a quarter turn per step, a tick per key, and the orbit tracks progress.
private struct Stage: View {
    var step: Int, turns: Int, state: DialState
    @Environment(\.pal) private var pal
    @Environment(\.windowSize) private var win

    private struct Orbit: Shape {
        func path(in r: CGRect) -> Path {
            Path { $0.addArc(center: CGPoint(x: r.midX, y: r.midY), radius: r.width * 0.48, startAngle: .degrees(-138), endAngle: .degrees(-42), clockwise: false) }
        }
    }
    private func at(_ deg: Double, _ r: CGFloat, _ w: CGFloat) -> CGPoint {
        let a = CGFloat((deg - 90) * .pi / 180)
        return CGPoint(x: w / 2 + r / 200 * w * cos(a), y: w / 2 + r / 200 * w * sin(a))
    }

    var body: some View {
        let narrow = win.width <= 860
        let d = narrow ? 128 : min(0.46 * win.height, 0.34 * win.width, 440)
        let w = d * 1.32, u = w / 200
        GeometryReader { geo in
            let c = UnitPoint(x: 0.5, y: 0.54)
            let far = hypot(geo.size.width / 2, geo.size.height * 0.54)
            ZStack {
                RadialGradient(stops: [.init(color: pal.subtle.color, location: 0), .init(color: pal.bg.color, location: 0.78)], center: c, startRadius: 0, endRadius: far)
                RadialGradient(stops: [.init(color: pal.text.alpha(0.07).color, location: 0), .init(color: pal.text.alpha(0).color, location: 0.46)], center: c, startRadius: 0, endRadius: far)
                Canvas { ctx, box in
                    var dots = Path()
                    for y in stride(from: 11, to: box.height + 11, by: 22) { for x in stride(from: 11, to: box.width + 11, by: 22) { dots.addEllipse(in: CGRect(x: x - 1.1, y: y - 1.1, width: 2.2, height: 2.2)) } }
                    ctx.fill(dots, with: .color(pal.text.alpha(0.09).color))
                }
                .mask(RadialGradient(stops: [.init(color: .black, location: 0), .init(color: .clear, location: 0.62)], center: c, startRadius: 0, endRadius: far))
                ZStack {
                    ZStack {
                        Orbit().stroke(pal.borderStrong.color, style: StrokeStyle(lineWidth: 0.6 * u, lineCap: .round, dash: [0.6 * u, 2.2 * u]))
                        Orbit().trim(from: 0, to: CGFloat(step) / 2).stroke(pal.text.color, style: StrokeStyle(lineWidth: 0.9 * u, lineCap: .round)).opacity(step > 0 ? 1 : 0).animation(Motion.ease(0.6), value: step)
                        ForEach(0 ..< 3, id: \.self) { i in
                            let on = i <= step, deg = Double(-48 + i * 48), r = (i == step ? 3.2 : 2.2) * u
                            Circle().fill((i < step ? pal.text : pal.bg).color).overlay(Circle().stroke((on ? pal.text : pal.borderStrong).color, lineWidth: (i == step ? 1.2 : 0.6) * u))
                                .frame(width: 2 * r, height: 2 * r).position(at(deg, 96, w))
                                .animation(Motion.ease(0.3), value: step)
                            let p = at(deg, 106, w), f = Type.ns(4.2 * u, mono: true)
                            Text(verbatim: "0\(i + 1)").font(Font(f as CTFont)).tracking(0.04 * 4.2 * u).foregroundStyle((on ? pal.text : pal.text4).color).fixedSize()
                                .position(x: p.x + 0.02 * 4.2 * u, y: p.y - f.ascender + (f.ascender - f.descender) / 2)
                        }
                    }
                    .frame(width: w, height: w)
                    Dial(turns: turns + step * 15, state: state, size: d, iconScale: d * 0.09 / (state == .success || state == .error ? 22 : 19))
                        .compositingGroup().shadow(color: .black.opacity(0.22), radius: 30, y: 30)
                }
                .frame(width: d, height: d)
                .padding(.top, narrow ? 26 : 0.04 * win.height)
                if !narrow {
                    HStack(spacing: 6) {
                        Icon("ShieldCheck", 13)
                        Txt("AES-256 · Argon2id · stays on this computer", 12, 400, pal.text4)
                    }
                    .foregroundStyle(pal.text4.color)
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 26)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipped()
        .overlay(alignment: narrow ? .bottom : .trailing) { pal.border.color.frame(width: narrow ? nil : 1, height: narrow ? 1 : nil) }
        .accessibilityHidden(true)
    }
}

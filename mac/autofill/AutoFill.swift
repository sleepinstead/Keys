// Keys in macOS AutoFill: Safari and other apps list it next to Apple's Passwords.
// Built by scripts/build.sh only when KEYS_AUTOFILL_PROFILE is set, because macOS runs it only with
// Apple's permission (a provisioning profile). See "Signing with an Apple Developer account" in README.md.
import AuthenticationServices
import SwiftUI

@objc(AutoFill)
final class AutoFill: ASCredentialProviderViewController {
    private let model = AutoFillModel()

    override func loadView() { view = NSHostingView(rootView: AutoFillView(model: model).frame(width: 400, height: 320)) }

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) { list(services, codes: false) }

    @available(macOS 15.0, *)
    override func prepareOneTimeCodeCredentialList(for services: [ASCredentialServiceIdentifier]) { list(services, codes: true) }

    override func prepareInterfaceForExtensionConfiguration() {
        model.cancel = { [weak self] in self?.extensionContext.completeExtensionConfigurationRequest() }
        model.connected = model.cancel
        model.start(connect: true)
    }

    /// Keys always asks which login, so nothing is handed over without a click.
    override func provideCredentialWithoutUserInteraction(for request: any ASCredentialRequest) {
        extensionContext.cancelRequest(withError: ASExtensionError(.userInteractionRequired))
    }

    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        list([request.credentialIdentity.serviceIdentifier], codes: false)
    }

    private func list(_ services: [ASCredentialServiceIdentifier], codes: Bool) {
        model.sites = services.map { $0.type == .URL ? $0.identifier : "https://\($0.identifier)" }
        model.codes = codes
        model.cancel = { [weak self] in self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled)) }
        model.picked = { [weak self] secret in
            guard let context = self?.extensionContext else { return }
            if #available(macOS 15.0, *), codes {
                context.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: secret.code ?? ""))
            } else {
                context.completeRequest(withSelectedCredential: ASPasswordCredential(user: secret.username, password: secret.password))
            }
        }
        model.start()
    }
}

@MainActor
final class AutoFillModel: ObservableObject {
    enum State { case loading, logins([(site: String, login: Login)]), code(String), problem(String) }
    @Published var state = State.loading
    var sites: [String] = []
    var codes = false
    var cancel: () -> Void = {}
    var picked: (KeysClient.Secret) -> Void = { _ in }
    var connected: (() -> Void)?
    private var client = KeysClient()

    func start(connect: Bool = false) {
        client.key = PairingKey.load()
        state = .loading
        Task {
            do {
                if connect || client.key == nil { try await pair() } else { try await load() }
            } catch let e as KeysClient.Failure where e.code == "NOT_PAIRED" {
                // Disconnected in Keys since.
                do { try await pair() } catch { state = .problem(error.localizedDescription) }
            } catch { state = .problem(error.localizedDescription) }
        }
    }

    func pick(_ site: String, _ login: Login) {
        Task { do { picked(try await client.fill(login.id, url: site)) } catch { state = .problem(error.localizedDescription) } }
    }

    private func load() async throws {
        var found: [(site: String, login: Login)] = []
        for site in sites {
            for l in try await client.logins(url: site) where (!codes || l.hasTotp) && !found.contains(where: { $0.login.id == l.id }) { found.append((site, l)) }
        }
        state = .logins(found)
    }

    private func pair() async throws {
        let request = try await client.startPairing()
        state = .code(request.code)
        while true {
            try await Task.sleep(for: .seconds(1))
            guard let key = try await client.finishPairing(request.requestId) else { continue }
            guard PairingKey.save(key) else { throw KeysClient.Failure("macOS wouldn’t save the connection.", "ERROR") }
            client.key = key
            if let connected { return connected() }
            return try await load()
        }
    }
}

struct AutoFillView: View {
    @ObservedObject var model: AutoFillModel

    var body: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack { Spacer(); Button("Cancel", action: model.cancel).keyboardShortcut(.cancelAction) }.padding(12)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading: ProgressView().controlSize(.small)
        case let .problem(text): message(text) { Button("Try again") { model.start() } }
        case let .code(code):
            message("In Keys, open Settings → Browser extension → Connect, and enter this code.") {
                Text(code).font(.system(size: 28, weight: .semibold, design: .monospaced)).tracking(6).textSelection(.enabled)
            }
        case let .logins(found) where found.isEmpty: message(model.codes ? "No two-factor codes for this site in Keys." : "No logins for this site in Keys.") {}
        case let .logins(found):
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(found, id: \.login.id) { f in
                        Button { model.pick(f.site, f.login) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.login.title).font(.system(size: 13, weight: .semibold))
                                if !f.login.username.isEmpty { Text(f.login.username).font(.system(size: 12)).foregroundStyle(.secondary) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }.padding(8)
            }
        }
    }

    private func message(_ text: String, @ViewBuilder _ below: () -> some View) -> some View {
        VStack(spacing: 14) { Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary); below() }.padding(28)
    }
}

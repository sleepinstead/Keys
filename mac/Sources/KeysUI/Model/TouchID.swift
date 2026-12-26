import CryptoKit
import Foundation
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import Security
import SwiftUI

/// Unlocking with Touch ID. The vault key is sealed to a key inside the Secure Enclave, which only answers
/// to a fingerprint enrolled when it was made. Filed in `touchid.json` under the vault's identity, which
/// changes with the password, so an old record never opens anything.
enum TouchID {
    private struct Record: Codable { var enclaveKey: Data, sender: Data, box: Data }
    private static var file: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()).appendingPathComponent("Library/Application Support/Keys/touchid.json")
    }
    /// The record can't open the vault any more, so it has to be set up again. The core answers with it too.
    static let stale = "TOUCH_ID_STALE"
    private static let info = Data("keys:touch-id:v1".utf8)

    private static var access: SecAccessControl? { SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], nil) }

    static var available: Bool { SecureEnclave.isAvailable && LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) }

    private static func read() -> [String: Record] { (try? JSONDecoder().decode([String: Record].self, from: Data(contentsOf: file))) ?? [:] }
    private static func write(_ all: [String: Record]) throws {
        if all.isEmpty { try? FileManager.default.removeItem(at: file); return }
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func has(_ id: String?) -> Bool { id.map { read()[$0] != nil } ?? false }
    static func remove(_ id: String?) { guard let id else { return }; var all = read(); if all.removeValue(forKey: id) != nil { try? write(all) } }

    static func seal(_ key: Data, to owner: P256.KeyAgreement.PublicKey) throws -> (sender: Data, box: Data) {
        let once = P256.KeyAgreement.PrivateKey()
        let wrap = try once.sharedSecretFromKeyAgreement(with: owner).hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info, outputByteCount: 32)
        return (once.publicKey.x963Representation, try AES.GCM.seal(key, using: wrap).combined!)
    }
    static func open(_ box: Data, _ sender: Data, _ agree: (P256.KeyAgreement.PublicKey) throws -> SharedSecret) throws -> Data {
        let wrap = try agree(P256.KeyAgreement.PublicKey(x963Representation: sender)).hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info, outputByteCount: 32)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: wrap)
    }

    /// Checks the password or PIN, then keeps the vault key for this Mac's fingerprints.
    static func turnOn(_ current: String) async throws {
        struct Reply: Decodable { var id: String, key: String }
        let r: Reply = try await Core.send("POST", "/device/key", ["current": current])
        guard var key = Data(base64Encoded: r.key),
              let access else { throw APIError(message: "Touch ID couldn’t be set up on this Mac", status: 0) }
        defer { key.resetBytes(in: 0 ..< key.count) }
        let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let sealed = try seal(key, to: enclave.publicKey)
        var all = read()
        all[r.id] = Record(enclaveKey: enclave.dataRepresentation, sender: sealed.sender, box: sealed.box)
        try write(all)
    }

    /// One wait for a finger. The sensor listens for the app's own window, so no system prompt appears:
    /// Apple's animated mark is part of the lock screen, with its shake for a wrong finger and its confirmation.
    @MainActor final class Wait {
        static let size: CGFloat = 64
        fileprivate let context = LAContext()
        private(set) var cancelled = false
        let mark: LAAuthenticationView
        init() { mark = LAAuthenticationView(context: context, controlSize: .regular) }
        func cancel() { cancelled = true; context.invalidate() }
    }

    /// The sensor only listens for the app in front.
    @MainActor static var listening: Bool {
        #if KEYS_AUDIT
        if ProcessInfo.processInfo.environment["KEYS_AUDIT_TOUCH"] != nil { return true }
        #endif
        return NSApp.isActive
    }

    /// Waits for a fingerprint, then opens the vault. Nil when the wait was called off.
    @MainActor static func unlock(_ id: String, _ wait: Wait) async throws -> VaultStatus? {
        guard let r = read()[id], let access else { return nil }
        let context = wait.context
        // The system refuses while the mark isn't on screen yet, or is scaled by an animation around it.
        for _ in 0 ..< 60 where wait.mark.window == nil || abs(wait.mark.convert(wait.mark.bounds, to: nil).width - Wait.size) > 0.01 { try? await Task.sleep(for: .milliseconds(25)) }
        #if KEYS_AUDIT
        // Without a checked finger the Secure Enclave refuses, as it does once this Mac's fingerprints change.
        let checked = ProcessInfo.processInfo.environment["KEYS_AUDIT_TOUCH"] == "stale"
        #else
        let checked = false
        #endif
        if !checked { do {
            guard try await context.evaluateAccessControl(access, operation: .useKeyKeyExchange, localizedReason: "unlock Keys") else { return nil }
        } catch let e as LAError {
            switch e.code {
            case .userCancel, .systemCancel, .appCancel, .invalidContext, .notInteractive: return nil
            case .authenticationFailed: throw APIError(message: "That fingerprint wasn’t recognised", status: 0)
            default: throw APIError(message: e.localizedDescription, status: 0)
            }
        } }
        // The finger is already checked: from here the system must never ask again in a window of its own.
        context.interactionNotAllowed = true
        let opened = await Task.detached {
            Result {
                let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: r.enclaveKey, authenticationContext: context)
                return try open(r.box, r.sender) { try enclave.sharedSecretFromKeyAgreement(with: $0) }
            }
        }.value
        // Fingerprints were added or removed on this Mac since it was set up.
        guard case .success(var key) = opened else {
            if wait.cancelled { return nil }
            throw APIError(message: "This Mac’s fingerprints changed, so Touch\u{A0}ID is off", status: 0, code: stale)
        }
        defer { key.resetBytes(in: 0 ..< key.count) }
        return try await Core.send("POST", "/device/unlock", ["id": id, "key": key.base64EncodedString()])
    }
}

struct TouchMark: NSViewRepresentable {
    var wait: TouchID.Wait
    func makeNSView(context: Context) -> NSView { wait.mark }
    func updateNSView(_ view: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { CGSize(width: TouchID.Wait.size, height: TouchID.Wait.size) }
}

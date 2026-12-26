// Talks to the running Keys app the way the browser extension does: a signed request to
// 127.0.0.1:5174, and an answer that has to prove it came from Keys.
import CryptoKit
import Foundation
import Security

struct Login: Decodable, Identifiable {
    let id, title, username: String
    let hasTotp: Bool
}

struct KeysClient {
    struct Failure: LocalizedError {
        let errorDescription: String?
        let code: String
        init(_ text: String, _ code: String) { errorDescription = text; self.code = code }
    }
    struct Pairing: Decodable { let requestId, code: String }
    struct Secret: Decodable { let username, password: String; let code: String? }

    var server = "http://127.0.0.1:5174"
    /// The pairing key: the token's SHA-256, which is what Keys stores.
    var key: String?

    static let origin = "keys-autofill://macos"

    func logins(url: String) async throws -> [Login] {
        struct Answer: Decodable { let logins: [Login] }
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "url", value: url)]
        // "+" would be read as a space.
        let encoded = (query.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return try decode(Answer.self, await send("GET", "/logins?" + encoded)).logins
    }

    func fill(_ id: String, url: String) async throws -> Secret {
        // Checked first, so a program sitting on Keys' port while Keys is closed learns nothing.
        _ = try await send("GET", "/status")
        return try decode(Secret.self, await send("POST", "/fill", ["id": id, "url": url]))
    }

    func startPairing() async throws -> Pairing {
        try decode(Pairing.self, await send("POST", "/pair", ["name": "Safari and other apps"], signed: false))
    }

    /// The pairing key once the code was typed into Keys, nil while it wasn't.
    func finishPairing(_ id: String) async throws -> String? {
        struct Answer: Decodable { let status: String; let token: String? }
        let a = try decode(Answer.self, await send("GET", "/pair/\(id)", signed: false))
        if a.status == "expired" { throw Failure("That code expired. Get a new one.", "EXPIRED") }
        return a.token.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw Failure("Keys gave an answer this can’t read.", "ERROR") }
    }

    private func mac(_ text: String, _ key: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(key.utf8)))).base64EncodedString()
    }

    private func send(_ method: String, _ path: String, _ body: [String: String]? = nil, signed: Bool = true) async throws -> Data {
        let full = "/api/extension" + path
        var r = URLRequest(url: URL(string: server + full)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        r.httpMethod = method
        r.setValue("1", forHTTPHeaderField: "x-keys-extension")
        r.setValue(Self.origin, forHTTPHeaderField: "origin")
        if let body {
            r.httpBody = try JSONEncoder().encode(body)
            r.setValue("application/json", forHTTPHeaderField: "content-type")
        }
        let nonce = UUID().uuidString
        if signed {
            guard let key else { throw Failure("Connect this to Keys first.", "NOT_PAIRED") }
            let time = String(Int(Date().timeIntervalSince1970 * 1000))
            let hash = Data(SHA256.hash(data: r.httpBody ?? Data())).base64EncodedString()
            r.setValue("\(time).\(nonce).\(mac("\(method)\n\(full)\n\(time)\n\(nonce)\n\(hash)", key))", forHTTPHeaderField: "x-keys-extension-auth")
        }
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: r), let http = response as? HTTPURLResponse else {
            throw Failure("Open Keys first, then try again.", "OFFLINE")
        }
        struct Problem: Decodable { let error: String; let code: String? }
        let problem = http.statusCode == 200 ? nil : try? JSONDecoder().decode(Problem.self, from: data)
        if signed, let key, problem?.code != "NOT_PAIRED", http.value(forHTTPHeaderField: "x-keys-proof") != mac("keys-server\n\(nonce)", key) {
            throw Failure("Another program is answering in place of Keys.", "OFFLINE")
        }
        guard http.statusCode == 200 else { throw Failure(problem?.error ?? "Keys answered \(http.statusCode).", problem?.code ?? "ERROR") }
        return data
    }
}

/// The pairing key in this extension's own keychain.
enum PairingKey {
    private static let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.keys.autofill", kSecAttrAccount: "pairing", kSecUseDataProtectionKeychain: true]

    static func load() -> String? {
        var out: CFTypeRef?
        SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        return (out as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func save(_ key: String?) -> Bool {
        SecItemDelete(item as CFDictionary)
        guard let key else { return true }
        return SecItemAdd(item.merging([kSecValueData: Data(key.utf8), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}

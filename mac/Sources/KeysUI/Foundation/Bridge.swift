import CKeys
import Foundation

/// An error from the core, as `{ error, code }` JSON (ApiError in web/src/api.ts).
struct APIError: LocalizedError {
    var message: String
    var status: Int
    var code: String?
    var errorDescription: String? { message }
    var isLocked: Bool { code == "LOCKED" }
}

/// Requests to the Rust core (core/src/lib.rs), without HTTP.
enum Core {
    static let onLocked = Notification.Name("keys.locked")
    static let onEvent = Notification.Name("keys.event")

    static func start(port: UInt16, version: String, updateURL: String, updateKey: String, bundle: String) -> String? {
        let message = keys_start(port, version, updateURL, updateKey, bundle) { event in
            guard let event else { return }
            let name = String(cString: event)
            DispatchQueue.main.async { NotificationCenter.default.post(name: Core.onEvent, object: name) }
        }
        guard let message else { return nil }
        defer { keys_free(message) }
        return String(cString: message)
    }

    static func stop() { keys_stop() }

    private final class Reply {
        let go: (Int, Data) -> Void
        init(_ go: @escaping (Int, Data) -> Void) { self.go = go }
    }

    static func raw(_ method: String, _ path: String, _ body: Data) async -> (Int, Data) {
        await withCheckedContinuation { done in
            let ctx = Unmanaged.passRetained(Reply { done.resume(returning: ($0, $1)) }).toOpaque()
            body.withUnsafeBytes { bytes in
                keys_request(method, path, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, { ctx, status, bytes, count in
                    let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
                    Unmanaged<Reply>.fromOpaque(ctx!).takeRetainedValue().go(Int(status), data)
                }, ctx)
            }
        }
    }

    /// Like `request` in api.ts: throws APIError, and tells the app when the vault has locked.
    @discardableResult
    static func request(_ method: String, _ path: String, _ body: Any? = nil) async throws -> Data {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) } ?? Data()
        let (status, out) = await raw(method, path, data)
        if (200 ..< 300).contains(status) { return out }
        let json = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any]
        let error = APIError(message: json?["error"] as? String ?? "Request failed (\(status))", status: status, code: json?["code"] as? String)
        if (status == 401 && error.code == "LOCKED") || (status == 503 && error.code == "NO_DATABASE") {
            await MainActor.run { NotificationCenter.default.post(name: Core.onLocked, object: nil) }
        }
        throw error
    }

    static func get<T: Decodable>(_ path: String, as type: T.Type = T.self) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request("GET", path))
    }

    static func send<T: Decodable>(_ method: String, _ path: String, _ body: Any? = nil, as type: T.Type = T.self) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(method, path, body))
    }

    /// The small synchronous helpers (generator, PIN rules).
    static func call(_ name: String, _ input: Any) -> Any? {
        guard let data = try? JSONSerialization.data(withJSONObject: input, options: .fragmentsAllowed),
              let out = keys_call(name, String(decoding: data, as: UTF8.self)) else { return nil }
        defer { keys_free(out) }
        return try? JSONSerialization.jsonObject(with: Data(String(cString: out).utf8), options: .fragmentsAllowed)
    }
}

/// `path?a=b` with the value escaped.
func query(_ path: String, _ items: [String: String]) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return path + "?" + items.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
}

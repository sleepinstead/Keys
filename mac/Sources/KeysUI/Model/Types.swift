import AppKit
import Foundation

// web/shared/types.ts

enum EntryType: String, Codable, CaseIterable { case login, note, apiKey, recovery, card, identity
    var one: String { switch self { case .login: "Login"; case .note: "Secure note"; case .apiKey: "API key"; case .recovery: "Recovery codes"; case .card: "Card"; case .identity: "Identity" } }
    var many: String { switch self { case .login: "Logins"; case .note: "Secure notes"; case .apiKey: "API keys"; case .recovery: "Recovery codes"; case .card: "Cards"; case .identity: "Identities" } }
    var inline: String { switch self { case .login: "login"; case .note: "secure note"; case .apiKey: "API key"; case .recovery: "recovery codes"; case .card: "card"; case .identity: "identity" } }
    var icon: Glyph { switch self { case .login: Glyph("KeyRound"); case .note: Glyph("NotebookPen"); case .apiKey: Glyph("FileKey2"); case .recovery: Glyph("LifeBuoy"); case .card: Glyph("CreditCard"); case .identity: Glyph("IdCard") } }
    /// Field labels change with the entry type; the stored shape stays the same.
    var usernameLabel: String { switch self { case .apiKey: "Key ID"; case .recovery: "Account"; default: "Username" } }
    var passwordLabel: String { self == .apiKey ? "Secret" : "Password" }
    var urlLabel: String { self == .apiKey ? "Endpoint" : "Website" }
    var notesLabel: String { self == .note ? "Note" : "Notes" }
    /// A username and website of its own; a card's or identity's list line is made from its fields.
    var hasSite: Bool { self != .note && fields.isEmpty }
    var fields: [DetailField] { switch self { case .card: DetailField.card; case .identity: DetailField.identity; default: [] } }
}

/// The fields of cards and identities, in the order they're shown (web/shared/details.ts).
struct DetailField: Identifiable { var id: String, label: String, secret = false, mono = false, placeholder = ""
    static let card = [DetailField(id: "holder", label: "Name on card"), DetailField(id: "number", label: "Card number", secret: true, mono: true), DetailField(id: "expiry", label: "Expires", mono: true, placeholder: "MM/YY"),
                       DetailField(id: "cvv", label: "Security code", secret: true, mono: true), DetailField(id: "pin", label: "PIN", secret: true, mono: true)]
    static let identity = [DetailField(id: "firstName", label: "First name"), DetailField(id: "lastName", label: "Last name"), DetailField(id: "email", label: "Email"), DetailField(id: "phone", label: "Phone"),
                           DetailField(id: "company", label: "Company"), DetailField(id: "address", label: "Address"), DetailField(id: "address2", label: "Address line 2"), DetailField(id: "city", label: "City"),
                           DetailField(id: "state", label: "State or region"), DetailField(id: "postcode", label: "Postcode"), DetailField(id: "country", label: "Country"),
                           DetailField(id: "birthday", label: "Birthday", placeholder: "YYYY-MM-DD")]
    /// As it reads inside a sentence.
    var what: String { label == "PIN" ? label : label.lowercased() }
}
struct Attachment: Decodable, Equatable, Identifiable { var id: String, name: String, size: Double, createdAt: Double }
struct Passkey: Decodable, Equatable, Identifiable { var credentialId: String, rpId: String, userName: String, userDisplayName: String, createdAt: Double; var id: String { credentialId } }
struct AutoBackup: Decodable, Equatable, Identifiable { var name: String, createdAt: Double, size: Double; var id: String { name } }
struct RecoveryKit: Decodable, Equatable { var recoveryKey: String, path: String, createdAt: Double }

let maxFileBytes = 10 * 1024 * 1024, maxFiles = 10, maxWebsites = 20

/// Two-factor codes, from the core.
enum Totp {
    static func code(_ key: String, at ms: Double = nowMs()) -> (code: String, period: Double)? {
        guard let r = Core.call("totp", ["key": key, "now": Int(ms)] as [String: Any]) as? [String: Any], let c = r["code"] as? String, let p = r["period"] as? Double else { return nil }
        return (c, p)
    }
}

struct CustomField: Codable, Equatable, Identifiable { var id: String; var label: String; var value: String; var hidden: Bool
    var json: [String: Any] { ["id": id, "label": label, "value": value, "hidden": hidden] } }
struct HistoryItem: Decodable, Equatable { var password: String; var changedAt: Double }
struct Breach: Decodable, Equatable { var count: Int; var checkedAt: Double }

struct Entry: Decodable, Equatable, Identifiable {
    var id: String, type: EntryType, title: String, username: String, password: String, url: String, notes: String, codes: String
    var categoryId: String?, favorite: Bool, icon: String, customFields: [CustomField]
    var totp: String, urls: [String], details: [String: String], attachments: [Attachment], passkeys: [Passkey]
    var passwordUpdatedAt: Double, history: [HistoryItem], breach: Breach?
    var createdAt: Double, updatedAt: Double, revision: Int
    var summary: EntrySummary {
        let line = type.fields.isEmpty ? nil : Core.call("subtitle", ["type": type.rawValue, "details": details] as [String: Any]) as? String
        return EntrySummary(id: id, type: type, title: title, username: line ?? username, url: url, categoryId: categoryId, favorite: favorite, icon: icon,
                     hasPassword: !password.isEmpty, hasTotp: !totp.isEmpty, createdAt: createdAt, updatedAt: updatedAt)
    }
    var input: EntryInput { EntryInput(type: type, title: title, username: username, password: password, url: url, notes: notes, codes: codes, categoryId: categoryId, favorite: favorite, icon: icon, customFields: customFields, totp: totp, urls: urls, details: details) }
}

struct EntryInput: Equatable {
    var type: EntryType = .login
    var title = "", username = "", password = "", url = "", notes = "", codes = ""
    var categoryId: String?
    var favorite = false
    var icon = ""
    var customFields: [CustomField] = []
    var totp = ""
    var urls: [String] = []
    var details: [String: String] = [:]
    var json: [String: Any] {
        ["type": type.rawValue, "title": title, "username": username, "password": password, "url": url, "notes": notes, "codes": codes,
         "categoryId": categoryId ?? NSNull(), "favorite": favorite, "icon": icon, "customFields": customFields.map(\.json),
         "totp": totp, "urls": urls, "details": details]
    }
}

struct EntrySummary: Decodable, Equatable, Identifiable {
    var id: String, type: EntryType, title: String, username: String, url: String
    var categoryId: String?, favorite: Bool, icon: String, hasPassword: Bool, hasTotp: Bool, createdAt: Double, updatedAt: Double
    var deletedAt: Double?
    var subtitle: String {
        if type == .note { return type.one }
        if !username.isEmpty { return username }
        let h = hostname(url)
        return h.isEmpty ? type.one : h
    }
}

struct Browser: Decodable, Equatable, Identifiable { var id: String; var name: String; var createdAt: Double; var lastUsedAt: Double? }
struct Category: Decodable, Equatable, Identifiable { var id: String; var name: String; var color: String?; var createdAt: Double }

struct GeneratorOptions: Codable, Equatable {
    var mode = "random"
    var length = 20, lowercase = true, uppercase = true, digits = true, symbols = true, excludeAmbiguous = false
    var words = 5, separator = "-", capitalize = true, includeNumber = true, pinLength = 6
    var json: [String: Any] {
        ["mode": mode, "length": length, "lowercase": lowercase, "uppercase": uppercase, "digits": digits, "symbols": symbols, "excludeAmbiguous": excludeAmbiguous,
         "words": words, "separator": separator, "capitalize": capitalize, "includeNumber": includeNumber, "pinLength": pinLength]
    }
    func generate() throws -> String {
        let r = Core.call("generate", json) as? [String: Any]
        if let p = r?["password"] as? String { return p }
        throw APIError(message: r?["error"] as? String ?? "Couldn’t generate", status: 0)
    }
    var entropy: Double { Core.call("entropy", json) as? Double ?? 0 }
}

struct Settings: Decodable, Equatable {
    struct HideIcons: Decodable, Equatable { var login = false, note = true, apiKey = true, recovery = true, card = true, identity = true
        subscript(_ t: EntryType) -> Bool { switch t { case .login: login; case .note: note; case .apiKey: apiKey; case .recovery: recovery; case .card: card; case .identity: identity } } }
    var autoLockMinutes = 5.0, clipboardClearSeconds = 30.0, outdatedDays = 365.0
    var breachCheckEnabled = false
    var lockOnHiddenSeconds = 0.0
    var lockOnSleep = true
    var generator = GeneratorOptions()
    var appearance = "system"
    var hideIcons = HideIcons()
    var categoriesEnabled = true
}

struct StorageInfo: Decodable, Equatable { var path: String; var isDefault: Bool; var available: Bool; var error: String?; var size: Double?; var canBrowse: Bool
    var fileName: String { (path as NSString).lastPathComponent } }
struct Device: Decodable, Equatable { var name: String; var platform: String; var lastSeenAt: Double }
struct Conflict: Decodable, Equatable, Identifiable { var path: String; var name: String; var modifiedAt: Double; var changes: Int; var id: String { path } }
struct SyncStatus: Decodable, Equatable { var revision: String; var devices: [Device]; var conflicts: [Conflict] }
struct PinStatus: Decodable, Equatable { var length: Int; var available: Bool; var attemptsLeft: Int }

struct Credential: Decodable, Equatable { var type: String; var length: Int?
    var isPin: Bool { type == "pin" }
    var isNone: Bool { type == "none" }
    var name: String { Credential.name(type) }
    static func name(_ t: String) -> String { t == "pin" ? "PIN" : t == "none" ? "no password or PIN" : "master password" } }

struct VaultStatus: Decodable, Equatable {
    var storage: StorageInfo, initialized: Bool, unlocked: Bool, lockoutUntil: Double?, expiresAt: Double?
    var settings: Settings?, appearance: String, pin: PinStatus?, credential: Credential, autoUnlock: Bool, recoveryKit: Bool
}

struct AuditItem: Decodable, Equatable, Identifiable {
    var id: String, title: String, icon: String, username: String, url: String, score: Int, crackTime: String
    var ageDays: Double, reuseCount: Int, breachCount: Int?, breachCheckedAt: Double?, issues: [String]
}
struct DuplicateGroup: Decodable, Equatable {
    struct Item: Decodable, Equatable, Identifiable { var id: String; var title: String; var updatedAt: Double; var extra: Bool }
    var username: String, site: String, items: [Item]
}
struct AuditReport: Decodable, Equatable {
    struct Totals: Decodable, Equatable { var logins: Int, weak: Int, reused: Int, outdated: Int, breached: Int, unchecked: Int, duplicates: Int }
    var generatedAt: Double, health: Int, totals: Totals, items: [AuditItem], reusedGroups: [[String]], duplicateGroups: [DuplicateGroup], breachCheckEnabled: Bool
}
struct ExportResult: Decodable { var filename: String; var mime: String; var content: String }
struct ImportResult: Decodable { var imported: Int; var skipped: Int; var categoriesCreated: Int; var source: String; var unsupported: Int? }
struct UpdateStatus: Decodable, Equatable { var state: String; var current: String?; var version: String?; var notes: String?; var dismissed: Bool?; var error: String? }

// ---------------------------------------------------------------- util.ts

func hostname(_ url: String) -> String {
    if url.isEmpty { return "" }
    return Core.call("host", url) as? String ?? url
}

/// Only http(s) links open, so a stored `javascript:` URL can't run.
func safeHref(_ url: String) -> URL? {
    let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !u.isEmpty, let c = URL(string: u.contains("://") ? u : "https://" + u), let s = c.scheme?.lowercased(), s == "https" || s == "http", c.host?.isEmpty == false else { return nil }
    return c
}

func openLink(_ url: URL) { NSWorkspace.shared.open(url) }

func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

func timeAgo(_ ts: Double) -> String {
    let s = ((ts - nowMs()) / 1000).rounded(), a = abs(s)
    if a < 60 { return "just now" }
    let (n, unit): (Double, NSCalendar.Unit) = a < 3600 ? (s / 60, .minute) : a < 86400 ? (s / 3600, .hour) : a < 86400 * 30 ? (s / 86400, .day)
        : a < 86400 * 365 ? (s / (86400 * 30), .month) : (s / (86400 * 365), .year)
    let v = Int((n + 0.5).rounded(.down)) // Math.round
    var c = DateComponents()
    switch unit { case .minute: c.minute = v; case .hour: c.hour = v; case .day: c.day = v; case .month: c.month = v; default: c.year = v }
    let f = RelativeDateTimeFormatter()
    f.dateTimeStyle = .named
    f.unitsStyle = .full
    return f.localizedString(from: c)
}

func formatDate(_ ts: Double) -> String {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("d MMM y")
    return f.string(from: Date(timeIntervalSince1970: ts / 1000))
}

func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) \(n == 1 ? one : many ?? one + "s")" }
let cloudFolders = "iCloud Drive, Google Drive"

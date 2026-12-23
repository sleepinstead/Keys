import XCTest
@testable import KeysUI

/// The Swift side of the bridge against a vault in a scratch folder: never the real one.
final class VaultTests: XCTestCase {
    static let home = FileManager.default.temporaryDirectory.appendingPathComponent("keys-tests-\(UUID().uuidString)")
    static var failure: String?
    static let password = "correct horse battery staple 42"

    override class func setUp() {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("HOME", home.path, 1)
        setenv("CFFIXED_USER_HOME", home.path, 1)
        failure = Core.start(port: UInt16.random(in: 20000 ..< 40000), version: "0.0.0", updateURL: "", updateKey: "", bundle: "")
    }
    override class func tearDown() { Core.stop(); try? FileManager.default.removeItem(at: home) }

    func testVaultRoundTrip() async throws {
        XCTAssertNil(Self.failure)
        var s: VaultStatus = try await Core.get("/status")
        try XCTSkipUnless(s.storage.path.contains(Self.home.lastPathComponent), "The core isn't using the scratch folder: \(s.storage.path)")
        XCTAssertFalse(s.initialized)

        s = try await Core.send("POST", "/setup", ["password": Self.password, "type": "password"])
        XCTAssert(s.unlocked)
        let blank: [String: Any] = ["type": "login", "title": "Éclair", "username": "me@example.com", "password": "S3cret 🔑", "url": "https://example.com", "notes": "one\ntwo",
                                    "codes": "", "categoryId": NSNull(), "favorite": true, "icon": "none", "customFields": []]
        let made: Entry = try await Core.send("POST", "/entries", blank)
        XCTAssertEqual(made.password, "S3cret 🔑")
        let list: [EntrySummary] = try await Core.get("/entries")
        XCTAssertEqual(list.map(\.title), ["Éclair"])
        XCTAssert(list[0].hasPassword)

        // Locked: requests fail, and the app is told once.
        try await Core.request("POST", "/lock")
        let told = expectation(forNotification: Core.onLocked, object: nil)
        do { let _: [EntrySummary] = try await Core.get("/entries"); XCTFail("read while locked") } catch { XCTAssertEqual((error as? APIError)?.isLocked, true) }
        await fulfillment(of: [told], timeout: 2)

        do { let _: VaultStatus = try await Core.send("POST", "/unlock", ["password": "wrong"]); XCTFail("wrong password accepted") } catch {
            XCTAssertEqual(error.localizedDescription, "Incorrect master password")
        }
        s = try await Core.send("POST", "/unlock", ["password": Self.password])
        XCTAssert(s.unlocked)
        let again: Entry = try await Core.get("/entries/\(made.id)")
        XCTAssertEqual(again.notes, "one\ntwo")
    }

    func testGeneratorFollowsItsOptions() throws {
        var o = GeneratorOptions()
        o.length = 40; o.symbols = false; o.excludeAmbiguous = true
        let p = try o.generate()
        XCTAssertEqual(p.count, 40)
        XCTAssert(p.allSatisfy { $0.isLetter || $0.isNumber })
        XCTAssertNil(p.firstIndex { "lI1O0".contains($0) })
        XCTAssertNotEqual(p, try o.generate())
        o = GeneratorOptions(mode: "passphrase", words: 6, separator: ".", capitalize: true, includeNumber: false)
        XCTAssertEqual(try o.generate().split(separator: ".").count, 6)
        o = GeneratorOptions(mode: "pin", pinLength: 8)
        XCTAssert(try o.generate().wholeMatch(of: #/\d{8}/#) != nil)
        XCTAssertEqual(GeneratorOptions().entropy, 130, accuracy: 3)
    }

    func testObviousPinsAreRefused() {
        for p in ["123456", "000000", "121212"] { XCTAssert(weakPin(p, 6), p) }
        XCTAssertFalse(weakPin("482915", 6))
        XCTAssertFalse(weakPin("1234", 6), "still typing")
    }

    func testLinksAndNames() {
        XCTAssertEqual(hostname("https://www.github.com/login"), "github.com")
        XCTAssertNil(safeHref("javascript:alert(1)"))
        XCTAssertNil(safeHref("file:///etc/passwd"))
        XCTAssertEqual(safeHref("example.com")?.absoluteString, "https://example.com")
        XCTAssertEqual(query("/x", ["a": "b&c=d é"]), "/x?a=b%26c%3Dd%20%C3%A9")
    }
}

final class WordingTests: XCTestCase {
    func testRelativeTimes() {
        let m = 60_000.0, h = 60 * m, d = 24 * h
        for (ago, want) in [(30_000, "just now"), (5 * m, "5 minutes ago"), (m, "1 minute ago"), (3 * h, "3 hours ago"), (d, "yesterday"), (4 * d, "4 days ago"), (31 * d, "last month"), (400 * d, "last year")] {
            XCTAssertEqual(timeAgo(nowMs() - ago), want)
        }
    }
    func testSizesAndPaths() {
        XCTAssertEqual(formatSize(900), "900 B")
        XCTAssertEqual(formatSize(40960), "40 KB")
        XCTAssertEqual(formatSize(2.5 * 1024 * 1024), "2.5 MB")
        XCTAssertEqual(shortPath("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Keys.sqlite"), "iCloud Drive/Keys.sqlite")
        XCTAssertEqual(shortPath("/Users/me/Documents/Keys.sqlite"), "~/Documents/Keys.sqlite")
        XCTAssertEqual(plural(1, "item"), "1 item")
        XCTAssertEqual(plural(2, "copy", "copies"), "2 copies")
    }
    func testMenuTypeahead() {
        let names = ["Edit", "Copy username", "Copy password", "Delete"], t = Typeahead()
        XCTAssertEqual(t.match("c", names, from: nil), 1)
        XCTAssertEqual(t.match("c", names, from: 1), 2)
        let u = Typeahead()
        XCTAssertEqual(u.match("d", names, from: 0), 3)
        XCTAssertNil(u.match("x", names, from: 0))
    }
}

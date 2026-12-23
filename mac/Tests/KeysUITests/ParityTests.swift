import XCTest
@testable import KeysUI

/// Reads the original's own source, so a change there that this app hasn't followed fails here.
final class ParityTests: XCTestCase {
    static let web = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../web/src").standardizedFileURL
    private func source(_ path: String) throws -> String { try String(contentsOf: Self.web.appendingPathComponent(path), encoding: .utf8) }

    /// The `--name: value` pairs of the first block after `start`.
    private func variables(_ css: String, _ start: String) throws -> [String: String] {
        let from = try XCTUnwrap(css.range(of: start)).upperBound, to = try XCTUnwrap(css.range(of: "\n}", range: from ..< css.endIndex)).lowerBound
        var out: [String: String] = [:]
        for line in css[from ..< to].split(separator: "\n") {
            guard let m = line.firstMatch(of: #/^\s*--([\w-]+):\s*([^;]+);/#) else { continue }
            out[String(m.1)] = String(m.2)
        }
        return out
    }
    private func color(_ v: String) -> RGBA? {
        if let m = v.wholeMatch(of: #/#([0-9a-f]{6})/#) { return UInt32(m.1, radix: 16).map { RGBA($0) } }
        let n = v.matches(of: #/[\d.]+/#).compactMap { Double($0.0) }
        if v.hasPrefix("oklch"), n.count >= 3 {
            let a = n.count > 3 ? n[3] : 1
            return RGBA(l: n[0], c: n[1], h: n[2], a: a > 1 ? a / 100 : a)
        }
        if v.hasPrefix("rgba"), n.count == 4 { return RGBA(n[0] / 255, n[1] / 255, n[2] / 255, n[3]) }
        return nil
    }
    private func check(_ vars: [String: String], _ p: Palette) {
        let pairs: [(String, RGBA)] = [
            ("bg", p.bg), ("bg-subtle", p.subtle), ("bg-muted", p.muted), ("bg-hover", p.hover), ("bg-active", p.active), ("border", p.border), ("border-strong", p.borderStrong),
            ("text", p.text), ("text-2", p.text2), ("text-3", p.text3), ("text-4", p.text4), ("primary", p.primary), ("primary-hover", p.primaryHover), ("on-primary", p.onPrimary),
            ("favorite", p.favorite), ("danger", p.danger), ("danger-hover", p.dangerHover), ("danger-text", p.dangerText), ("danger-soft", p.dangerSoft), ("danger-line", p.dangerLine),
            ("warn-text", p.warnText), ("warn-soft", p.warnSoft), ("warn-line", p.warnLine), ("good", p.good), ("good-text", p.goodText), ("good-soft", p.goodSoft), ("good-line", p.goodLine),
            ("overlay", p.overlay), ("tooltip-bg", p.tooltipBg), ("tooltip-text", p.tooltipText), ("sk", p.sk),
        ]
        for (name, mine) in pairs {
            guard let v = vars[name], let theirs = color(v) else { XCTFail("--\(name) not found or not a colour: \(vars[name] ?? "-")"); continue }
            XCTAssertEqual(mine.hex, theirs.hex, "--\(name)")
            XCTAssertEqual(mine.a, theirs.a, accuracy: 0.001, "--\(name) opacity")
        }
    }

    func testLightColours() throws { check(try variables(source("styles.css"), "\n:root {"), .light) }
    func testDarkColours() throws { check(try variables(source("styles.css"), "\n:root[data-theme='dark'] {"), .darkMode) }

    func testIncreasedContrast() throws {
        let css = try source("styles.css")
        let block = String(css[try XCTUnwrap(css.range(of: "@media (prefers-contrast: more) {")).upperBound...])
        let vars = try variables(block.replacingOccurrences(of: "  :root {", with: ":root {"), "\n:root {")
        XCTAssertEqual(Palette.light.contrast.border.hex, color(vars["border"] ?? "")?.hex)
        XCTAssertEqual(Palette.light.contrast.borderStrong.hex, color(vars["border-strong"] ?? "")?.hex)
    }

    func testSettingsSearchWords() throws {
        let ts = try source("components/SettingsView.tsx")
        let block = try XCTUnwrap(ts.firstMatch(of: #/const searchTerms = \{([\s\S]*?)\n\};/#)).1
        let theirs = Dictionary(uniqueKeysWithValues: block.matches(of: #/(\w+): '([^']*)'/#).map { (String($0.1), String($0.2)) })
        XCTAssertEqual(theirs.count, 11)
        XCTAssert(SettingsSearch.sections(["updates"]).contains("updates"), "only the Mac app has this one")
        // Each word on its own must lead to its section.
        for (key, words) in theirs {
            for word in words.split(separator: " ") { XCTAssert(SettingsSearch.sections(SettingsSearch.terms(String(word))).contains(key), "\(word) → \(key)") }
        }
        XCTAssert(SettingsSearch.sections(["zzz"]).isEmpty)
        XCTAssertEqual(SettingsSearch.sections(SettingsSearch.terms("Bitwarden import")), ["backup"])
    }

    func testEveryIconUsedExists() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/KeysUI").standardizedFileURL
        var names = Set<String>()
        for case let f as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! where f.pathExtension == "swift" {
            for m in try String(contentsOf: f, encoding: .utf8).matches(of: #/(?:Glyph|Icon)\("([A-Z]\w+)"/#) { names.insert(String(m.1)) }
        }
        XCTAssertGreaterThan(names.count, 40)
        for n in names { XCTAssertFalse(Icons.parts(n).isEmpty, "no icon called \(n)") }
    }

    func testBundledFontsLoad() {
        XCTAssertEqual(Type.ns(14).familyName?.contains("Inter"), true)
        XCTAssertEqual(Type.ns(14, mono: true).familyName?.contains("Geist Mono"), true)
    }
}

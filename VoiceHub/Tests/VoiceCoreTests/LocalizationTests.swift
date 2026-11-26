import XCTest

/// Guards the EN/FR localization. A missing or malformed French entry is
/// invisible at runtime — the key silently falls back to English — so we verify
/// coverage and format-placeholder parity here instead.
final class LocalizationTests: XCTestCase {

    /// Package root, derived from this file's compile-time path.
    private var root: URL {
        URL(fileURLWithPath: #filePath)          // …/Tests/VoiceCoreTests/LocalizationTests.swift
            .deletingLastPathComponent()          // …/Tests/VoiceCoreTests
            .deletingLastPathComponent()          // …/Tests
            .deletingLastPathComponent()          // package root (VoiceHub/)
    }

    private func strings(_ locale: String) throws -> [String: String] {
        let url = root.appendingPathComponent("Localizations/\(locale).lproj/Localizable.strings")
        guard let dict = NSDictionary(contentsOf: url) as? [String: String] else {
            throw XCTSkip("missing \(locale) strings at \(url.path)")
        }
        return dict
    }

    private func placeholders(_ s: String) -> [String] {
        // Count %@ and %lld (the two specifiers we use), order-sensitive.
        var out: [String] = []
        var i = s.startIndex
        while let r = s.range(of: "%", range: i..<s.endIndex) {
            let rest = s[r.upperBound...]
            if rest.hasPrefix("@") { out.append("%@") }
            else if rest.hasPrefix("lld") { out.append("%lld") }
            i = r.upperBound
        }
        return out
    }

    func testFrenchCoversEveryEnglishKey() throws {
        let en = try strings("en")
        let fr = try strings("fr")
        XCTAssertFalse(en.isEmpty, "English strings failed to load")
        let missing = en.keys.filter { fr[$0] == nil }.sorted()
        XCTAssertTrue(missing.isEmpty, "French is missing \(missing.count) key(s): \(missing)")
    }

    func testFrenchTranslationsAreNotJustTheEnglishKey() throws {
        let fr = try strings("fr")
        // A few representative keys that MUST differ from their English source
        // (proper-noun-only strings like "Turbo (EN)" are legitimately identical).
        for key in ["Dictate", "Speech to Text", "Models", "Relaunch"] {
            XCTAssertNotEqual(fr[key], key, "\(key) looks untranslated in French")
        }
    }

    func testFormatPlaceholdersMatchBetweenLocales() throws {
        let en = try strings("en")
        let fr = try strings("fr")
        for (key, enVal) in en {
            guard let frVal = fr[key] else { continue }
            XCTAssertEqual(placeholders(enVal).sorted(), placeholders(frVal).sorted(),
                           "placeholder mismatch for key: \(key)\n  en: \(enVal)\n  fr: \(frVal)")
        }
    }
}

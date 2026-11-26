import XCTest
@testable import VoiceCore

/// Coverage for THE canonical voice catalog and its strict resolver.
///
/// These exist because the bug they guard against was invisible: three
/// hand-written maps drifted apart, and an unmapped friendly name silently
/// resolved to River — so a profile configured for "Liam" spoke in someone
/// else's voice and nothing anywhere reported a problem.
final class KokoroVoiceCatalogTests: XCTestCase {

    // MARK: - Catalog integrity

    func testCatalogLoadsAndIsNotEmpty() {
        XCTAssertFalse(KokoroVoiceCatalog.all.isEmpty, "catalog failed to load")
        XCTAssertFalse(KokoroVoiceCatalog.available.isEmpty, "no servable voices")
    }

    /// Every catalog entry must name a voice that is really in the archive — a
    /// catalog that promises voices the model can't produce is worse than none.
    func testEveryCatalogEntryExistsInTheInstalledArchive() throws {
        guard let installed = KokoroVoiceCatalog.installedIDs else {
            throw XCTSkip("Kokoro archive not installed at \(Paths.kokoroVoicesArchive); run scripts/bootstrap-models.sh for integration checks")
        }
        for voice in KokoroVoiceCatalog.all {
            XCTAssertTrue(installed.contains(voice.id),
                          "catalog lists \(voice.name) (\(voice.id)) but the archive has no such member")
        }
    }

    /// And the reverse: nothing installed may be missing from the catalog, or
    /// new voices would silently stay invisible after a model update.
    func testEveryInstalledVoiceIsCatalogued() throws {
        guard let installed = KokoroVoiceCatalog.installedIDs else {
            throw XCTSkip("Kokoro archive not installed at \(Paths.kokoroVoicesArchive); run scripts/bootstrap-models.sh for integration checks")
        }
        let catalogued = Set(KokoroVoiceCatalog.all.map(\.id))
        let missing = installed.subtracting(catalogued).sorted()
        XCTAssertTrue(missing.isEmpty,
                      "installed but not in the catalog: \(missing) — re-run scripts/gen-voice-catalog.py")
    }

    func testFriendlyNamesAreUnique() {
        let names = KokoroVoiceCatalog.all.map { $0.name.lowercased() }
        XCTAssertEqual(Set(names).count, names.count,
                       "duplicate friendly names would make resolution ambiguous")
    }

    func testRawIDsAreUnique() {
        let ids = KokoroVoiceCatalog.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testUnservedVoicesCarryAReason() {
        for voice in KokoroVoiceCatalog.all where !voice.served {
            XCTAssertNotNil(voice.unavailableReason,
                            "\(voice.name) is unserved but gives no reason to the caller")
        }
    }

    // MARK: - Locale metadata

    func testLocaleMetadataMatchesTheVoiceIDPrefix() {
        // Kokoro encodes locale in the id prefix: a=en-US, b=en-GB, e=es, f=fr…
        let expected: [Character: String] = [
            "a": "en-US", "b": "en-GB", "e": "es-ES", "f": "fr-FR",
            "i": "it-IT", "p": "pt-BR", "h": "hi-IN", "j": "ja-JP", "z": "zh-CN",
        ]
        for voice in KokoroVoiceCatalog.all {
            guard let prefix = voice.id.first, let locale = expected[prefix] else {
                XCTFail("unrecognized id prefix for \(voice.id)"); continue
            }
            XCTAssertEqual(voice.locale, locale, "wrong locale on \(voice.name)")
        }
    }

    func testAmericanAndBritishVoicesAreGroupedSeparately() {
        let groups = Dictionary(grouping: KokoroVoiceCatalog.available, by: \.group)
        XCTAssertNotNil(groups["American English"])
        XCTAssertNotNil(groups["British English"])
        for voice in groups["American English"] ?? [] { XCTAssertEqual(voice.locale, "en-US") }
        for voice in groups["British English"] ?? [] { XCTAssertEqual(voice.locale, "en-GB") }
    }

    func testGenderMatchesTheVoiceIDPrefix() {
        for voice in KokoroVoiceCatalog.all {
            let expected = voice.id.dropFirst().first == "f" ? "female" : "male"
            XCTAssertEqual(voice.gender, expected, "wrong gender on \(voice.id)")
        }
    }

    // MARK: - Backward compatibility

    /// Compatibility aliases may be persisted by API clients. If one stops
    /// resolving, or resolves to another raw id, callers change voice silently.
    func testExistingClientAliasesStillResolveToTheSameVoice() {
        let contract: [String: String] = [
            "Heart": "af_heart", "River": "af_river", "Kore": "af_kore",
            "Sarah": "af_sarah", "Bella": "af_bella",
            "Michael": "am_michael", "Adam": "am_adam", "Onyx": "am_onyx",
            "Santa": "am_santa", "Echo": "am_echo",
            "Emma": "bf_emma", "Lewis": "bm_lewis", "Daniel": "bm_daniel",
            "George": "bm_george", "Siwis FR": "ff_siwis",
        ]
        for (alias, id) in contract {
            guard case .resolved(let voice) = KokoroVoiceCatalog.resolve(alias) else {
                XCTFail("\(alias) no longer resolves — this breaks a live client"); continue
            }
            XCTAssertEqual(voice.id, id, "\(alias) now maps to \(voice.id), was \(id)")
        }
    }

    /// Archive voices that are installed but intentionally unavailable remain
    /// visible with a reason.
    func testPreviouslyUnreachableVoicesAreNowSelectable() {
        for name in ["Liam", "Eric", "Onyx", "Echo", "Fenrir", "Puck", "Santa", "Fable"] {
            guard case .resolved(let voice) = KokoroVoiceCatalog.resolve(name) else {
                XCTFail("\(name) is installed but still not resolvable"); continue
            }
            XCTAssertTrue(voice.served)
        }
    }

    // MARK: - Strict resolution

    func testRawIDsResolveDirectly() {
        guard case .resolved(let voice) = KokoroVoiceCatalog.resolve("am_liam") else {
            return XCTFail("raw id did not resolve")
        }
        XCTAssertEqual(voice.name, "Liam")
    }

    func testResolutionIsCaseInsensitive() {
        for spelling in ["onyx", "ONYX", "oNyX", "AM_ONYX"] {
            guard case .resolved(let voice) = KokoroVoiceCatalog.resolve(spelling) else {
                XCTFail("\(spelling) did not resolve"); continue
            }
            XCTAssertEqual(voice.id, "am_onyx")
        }
    }

    func testSurroundingWhitespaceIsTolerated() {
        guard case .resolved(let voice) = KokoroVoiceCatalog.resolve("  Liam \n") else {
            return XCTFail("whitespace-padded name did not resolve")
        }
        XCTAssertEqual(voice.id, "am_liam")
    }

    /// THE core guarantee: an unknown voice is an error, never a substitution.
    func testUnknownVoiceIsRejectedAndNeverFallsBack() {
        for bogus in ["Nonexistent", "af_nobody", "Liamm", "Michael Jr"] {
            switch KokoroVoiceCatalog.resolve(bogus) {
            case .unknown(let requested):
                XCTAssertEqual(requested, bogus)
            case .resolved(let voice):
                XCTFail("\(bogus) silently became \(voice.name) — the exact bug this prevents")
            case .unavailable:
                XCTFail("\(bogus) is not a catalogued voice; expected .unknown")
            }
        }
    }

    /// An installed-but-unsupported voice must be refused with its own reason,
    /// distinct from a typo, so a caller can tell "wrong name" from "can't".
    func testUnservedVoiceIsRefusedWithAReason() {
        switch KokoroVoiceCatalog.resolve("Alpha JA") {
        case .unavailable(let voice, let reason):
            XCTAssertEqual(voice.id, "jf_alpha")
            XCTAssertFalse(reason.isEmpty)
        default:
            XCTFail("a Japanese voice must not be served by this build")
        }
    }

    func testUnservedVoicesAreAbsentFromTheAvailableList() {
        let availableIDs = Set(KokoroVoiceCatalog.available.map(\.id))
        for voice in KokoroVoiceCatalog.all where !voice.served {
            XCTAssertFalse(availableIDs.contains(voice.id),
                           "\(voice.name) is unserved but offered as available")
        }
        XCTAssertFalse(KokoroVoiceCatalog.availableNames.contains("Alpha JA"))
    }

    /// Only an omitted voice may take the default.
    func testOmittedVoiceUsesTheDefault() {
        for empty in [nil, "", "   "] as [String?] {
            guard case .resolved(let voice) = KokoroVoiceCatalog.resolve(empty) else {
                XCTFail("omitted voice did not fall back to the default"); continue
            }
            XCTAssertEqual(voice.name, KokoroVoiceCatalog.defaultName)
        }
    }

    func testDefaultVoiceIsItselfAvailable() {
        let name = KokoroVoiceCatalog.defaultName
        XCTAssertTrue(KokoroVoiceCatalog.availableNames.contains(name),
                      "the default voice must be one this build can actually speak")
    }

    // MARK: - Served-language policy (English, French, Spanish only)

    func testOnlyEnglishFrenchAndSpanishAreServed() {
        let allowed: Set<String> = ["en-US", "en-GB", "fr-FR", "es-ES"]
        for voice in KokoroVoiceCatalog.available {
            XCTAssertTrue(allowed.contains(voice.locale),
                          "\(voice.name) (\(voice.locale)) should not be served")
        }
    }

    func testJapaneseChineseAndHindiAreNeverServed() {
        for voice in KokoroVoiceCatalog.all
        where ["ja-JP", "zh-CN", "hi-IN"].contains(voice.locale) {
            XCTAssertFalse(voice.served,
                           "\(voice.name) has no bundled phonemizer and would speak garbage")
        }
    }
}

/// The archive reader that backs the installed-voice check.
final class ZipDirectoryTests: XCTestCase {

    func testReadsEveryMemberOfTheVoiceArchive() throws {
        guard let names = ZipDirectory.entryNames(at: Paths.kokoroVoicesArchive) else {
            throw XCTSkip("Kokoro archive not installed at \(Paths.kokoroVoicesArchive); run scripts/bootstrap-models.sh for integration checks")
        }
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix(".npy") })
        XCTAssertTrue(names.contains("af_heart.npy"))
        XCTAssertEqual(names.count, Set(names).count, "duplicate members")
    }

    func testMissingArchiveReturnsNilRatherThanCrashing() {
        XCTAssertNil(ZipDirectory.entryNames(at: "/nonexistent/voices.bin"))
    }

    func testNonZipFileReturnsNil() throws {
        let path = NSTemporaryDirectory() + "voicehub-test-notazip-\(UUID().uuidString)"
        try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNil(ZipDirectory.entryNames(at: path))
    }
}

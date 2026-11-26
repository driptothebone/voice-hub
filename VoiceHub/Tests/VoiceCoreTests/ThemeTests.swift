import CryptoKit
import SwiftUI
import XCTest
import TicToolsTheme
@testable import VoiceCore

/// Voice Hub on the shared suite theme kit (TicToolsTheme 1.2.3): stored
/// choices survive the switch, missing or unknown values fall back to the
/// owner's defaults (Retro, App colour, sweep on), Voice Hub keeps its own
/// brand and backdrop, and the vendored kit is the unmodified kit.
final class ThemeTests: XCTestCase {
    private var suite = ""
    /// VoiceHub/, from this file's compile-time path.
    private let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var defaults: UserDefaults!

    override func setUp() {
        let throwaway = ThrowawayDefaults.make("VoiceHub.ThemeTests")
        suite = throwaway.suite
        defaults = throwaway.defaults
    }

    override func tearDown() {
        defaults = nil
        ThrowawayDefaults.remove(suite)
    }

    func testMissingSpeechModelsShowOneWarningWithoutTreatingDisabledEnginesAsMissing() {
        XCTAssertTrue(SpeechModelWarning.isNeeded(whisperInstalled: false, kokoroAvailable: false))
        XCTAssertTrue(SpeechModelWarning.isNeeded(whisperInstalled: false, kokoroAvailable: true))
        XCTAssertTrue(SpeechModelWarning.isNeeded(whisperInstalled: true, kokoroAvailable: false))
        XCTAssertFalse(SpeechModelWarning.isNeeded(whisperInstalled: true, kokoroAvailable: true))
    }

    func testModelWarningOrangeMeetsSmallTextContrastInEveryTheme() throws {
        func luminance(_ color: NSColor) throws -> Double {
            let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> Double {
                let c = Double(value)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        for (theme, scheme, appearance) in [(VisualTheme.retro, ColorScheme.dark, NSAppearance.Name.darkAqua),
                                            (.standard, .light, .aqua), (.standard, .dark, .darkAqua)] {
            let ink = NSColor(SpeechModelWarning.color(theme: theme, scheme: scheme))
            var background = NSColor.black
            try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                background = theme == .retro ? NSColor(CRTPalette.panel) : NSColor.windowBackgroundColor
                background = background.usingColorSpace(.sRGB)!
            }
            let a = try luminance(ink), b = try luminance(background)
            let contrast = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            print("model warning contrast \(theme.rawValue)/\(scheme): \(contrast)")
            XCTAssertGreaterThanOrEqual(contrast, 4.5)
            let rgb = try XCTUnwrap(ink.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(rgb.redComponent, rgb.greenComponent)
            XCTAssertGreaterThan(rgb.greenComponent, rgb.blueComponent)
            XCTAssertEqual(rgb.alphaComponent, 1)
        }
    }

    // MARK: Stored preferences

    func testKeysAndRawValuesStayTheOnesExistingUsersHave() {
        XCTAssertEqual(VisualTheme.defaultsKey, "visualTheme", "the key Voice Hub has always used")
        XCTAssertEqual(VisualTheme.standard.rawValue, "standard")
        XCTAssertEqual(VisualTheme.retro.rawValue, "retro")
        XCTAssertEqual(AccentChoice.defaultsKey, "accentColour")
        XCTAssertEqual(ThemePreferences.sweepDefaultsKey, "crtSweepEnabled")
        XCTAssertEqual(MenuBarIconStyle.colouredDefaultsKey, "interface.colouredMenuBarIcon")
    }

    func testFreshInstallIsRetroWithAppColourAndSweepOn() {
        let prefs = ThemePreferences.resolve(defaults: defaults)
        XCTAssertEqual(prefs.theme, .retro)
        XCTAssertEqual(prefs.accentChoice, .app)
        XCTAssertTrue(prefs.crtSweepEnabled)
        XCTAssertEqual(MenuBarIconStyle.resolve(defaults: defaults), MenuBarIconStyle(theme: .retro, coloured: true))
    }

    func testExistingStandardChoiceIsKept() {
        defaults.set("standard", forKey: "visualTheme")
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).theme, .standard)
        XCTAssertEqual(MenuBarIconStyle.resolve(defaults: defaults).theme, .standard)
        defaults.set("retro", forKey: "visualTheme")
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).theme, .retro)
    }

    func testUnknownOrMistypedValuesFallBackToTheDefaults() {
        defaults.set("neon", forKey: "visualTheme")
        defaults.set("purple", forKey: "accentColour")
        defaults.set("yes", forKey: "crtSweepEnabled")
        let prefs = ThemePreferences.resolve(defaults: defaults)
        XCTAssertEqual(prefs.theme, .retro)
        XCTAssertEqual(prefs.accentChoice, .app)
        XCTAssertTrue(prefs.crtSweepEnabled)
        XCTAssertEqual(MenuBarIconStyle.resolve(defaults: defaults).theme, .retro)
        defaults.set(42, forKey: "visualTheme")
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).theme, .retro)
    }

    func testStoredAccentAndSweepChoicesAreKept() {
        defaults.set("system", forKey: "accentColour")
        defaults.set(false, forKey: "crtSweepEnabled")
        let prefs = ThemePreferences.resolve(defaults: defaults)
        XCTAssertEqual(prefs.accentChoice, .system)
        XCTAssertFalse(prefs.crtSweepEnabled)
    }

    func testSweepRunsOnlyInRetroWithTheSwitchOnAndMotionAllowed() {
        XCTAssertTrue(ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: false))
        XCTAssertFalse(ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: true))
        XCTAssertFalse(ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: false, reduceMotion: false))
        XCTAssertFalse(ThemePreferences.effectiveSweep(theme: .standard, crtSweepEnabled: true, reduceMotion: false))
    }

    func testStandardTintFollowsTheAccentChoice() {
        XCTAssertNotNil(ThemePreferences.controlTint(brand: .app, theme: .standard, accentChoice: .app))
        XCTAssertNil(ThemePreferences.controlTint(brand: .app, theme: .standard, accentChoice: .system),
                     "System accent adds no tint at all")
        XCTAssertNotNil(ThemePreferences.controlTint(brand: .app, theme: .retro, accentChoice: .system),
                        "Retro always wears the app's colour")
    }

    func testMenuBarIconColourRequiresRetroAndEnabledPreference() {
        XCTAssertTrue(MenuBarIconStyle(theme: .retro, coloured: true).usesColour)
        XCTAssertFalse(MenuBarIconStyle(theme: .retro, coloured: false).usesColour)
        XCTAssertFalse(MenuBarIconStyle(theme: .standard, coloured: true).usesColour)
        defaults.set(false, forKey: MenuBarIconStyle.colouredDefaultsKey)
        XCTAssertEqual(MenuBarIconStyle.resolve(defaults: defaults), MenuBarIconStyle(theme: .retro, coloured: false))
    }

    // MARK: Brand

    /// Voice Hub keeps its red, its wordmark and its own (fainter) shipped
    /// backdrop, value for value (owner, 2026-10-04).
    func testVoiceHubBrandAndBackdrop() {
        let brand = TicToolsBrand.app
        XCTAssertEqual(brand, .voiceHub)
        XCTAssertEqual(brand.accent.hex, "#EE262E")
        XCTAssertEqual(brand.wordmark, "VOICE-HUB")
        XCTAssertEqual(brand.name, "Voice Hub")
        XCTAssertEqual(brand.wordmarkFace.hex, "#FFFFFF")
        XCTAssertEqual(brand.standardAccent(dark: false).hex, "#EE262E", "red holds 3:1 on white unchanged")
        // Owner (2026-11-10): the suite's one backdrop recipe in Voice Hub's red.
        let backdrop = brand.backdrop
        XCTAssertEqual(backdrop, .derived(accent: brand.accent, gain: brand.backdropGain))
        XCTAssertEqual(backdrop.grid.hex, "#EE262E")
        XCTAssertGreaterThan(backdrop.washOpacity, 0.07, "brighter than the old hand-set 7% wash")
        XCTAssertGreaterThan(backdrop.coolWashOpacity, 0, "gets the shared teal counter-wash")
    }

    // MARK: Console signal

    func testSignalArbitrationKeepsRecordingVisibleAboveConcurrentWork() {
        XCTAssertEqual(CRTSignalState.resolve(stt: .recording, playback: .generating), .recording)
        XCTAssertEqual(CRTSignalState.resolve(stt: .recording, playback: .playing), .recording)
        XCTAssertEqual(CRTSignalState.resolve(stt: .transcribing, playback: .playing), .processing)
    }

    func testPlaybackAndIdleSignalStates() {
        XCTAssertEqual(CRTSignalState.resolve(stt: .idle, playback: .generating), .processing)
        XCTAssertEqual(CRTSignalState.resolve(stt: .idle, playback: .playing), .speaking)
        XCTAssertEqual(CRTSignalState.resolve(stt: .idle, playback: .paused), .paused)
        XCTAssertEqual(CRTSignalState.resolve(stt: .idle, playback: .idle), .standby)
    }

    /// Status colours are semantic, never the accent.
    func testSignalStatesUseStatusTones() {
        XCTAssertEqual(CRTSignalState.recording.tone, .problem)
        XCTAssertEqual(CRTSignalState.processing.tone, .warning)
        XCTAssertEqual(CRTSignalState.speaking.tone, .good)
        XCTAssertEqual(CRTSignalState.standby.tone, .off)
        XCTAssertEqual(CRTSignalState.paused.tone, .off)
        for tone in StatusTone.allCases {
            XCTAssertGreaterThanOrEqual(ColorDistance.ciede2000(tone.retroShade, TicToolsBrand.app.accent), 12)
        }
    }

    /// Owner spec 2026-10-05: REC with a blinking red dot, a tarnished dot on
    /// standby, PROCESSING with a blinking cursor and no glyph, SPEAKING,
    /// PAUSED. No "LIVE", no cross, no typed ● in any word.
    func testConsoleWordsAndGlyphs() throws {
        let english = try XCTUnwrap(NSDictionary(contentsOf: packageRoot
            .appendingPathComponent("Localizations/en.lproj/Localizable.strings")) as? [String: String])
        let words: [CRTSignalState: String] = [.standby: "STANDBY", .recording: "REC", .processing: "PROCESSING",
                                               .speaking: "SPEAKING", .paused: "PAUSED"]
        for (state, word) in words {
            XCTAssertEqual(state.label, LocalizedStringKey(word))
            let shown = try XCTUnwrap(english[word], "\(word) has no English string")
            XCTAssertFalse(shown.contains("LIVE"))
            XCTAssertFalse(shown.contains("●"), "the dot is drawn, never typed")
            XCTAssertFalse(shown.contains("×"))
        }
        XCTAssertNil(english["● REC / LIVE"])
        XCTAssertEqual(CRTSignalState.recording.glyph, .dot(.problem))
        XCTAssertEqual(CRTSignalState.standby.glyph, .tarnishedDot)
        XCTAssertEqual(CRTSignalState.processing.glyph, .none)
        XCTAssertEqual(CRTSignalState.speaking.glyph, .dot(.good))
        XCTAssertEqual(CRTSignalState.paused.glyph, .pause)
        XCTAssertEqual(Set(words.keys.filter(\.blinks)), [.recording, .processing])
    }

    /// Owner (2026-10-05): no cross anywhere for recording. The STT badge
    /// uses the REC dot; no popover view draws the kit's problem mark (a
    /// pixel cross in Retro, `xmark.circle.fill` in Standard).
    func testRecordingNeverShowsTheProblemCross() throws {
        XCTAssertEqual(RecordingBadge.standardSymbol, "record.circle.fill")
        XCTAssertFalse(RecordingBadge.standardSymbol.contains("xmark"))
        XCTAssertNotEqual(RecordingBadge.standardSymbol, StatusTone.problem.symbolName)
        XCTAssertEqual(CRTSignalState.recording.glyph, .dot(.problem))
        let sources = packageRoot.appendingPathComponent("Sources/VoiceCore")
        for file in ["VoicePopover.swift", "STTSection.swift", "TTSSection.swift", "VoiceHubTheme.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for mark in ["StatusLine(.problem", "StatusIndicator(.problem", "StatusBadge(.problem"] {
                XCTAssertFalse(text.contains(mark), "\(file) draws the problem cross via \(mark)")
            }
        }
    }

    func testBlinkAlternatesAndHoldsStillUnderReduceMotion() {
        let half = CRTSignalState.blinkHalfPeriod
        let phases = (0..<6).map { CRTSignalState.blinkLit(elapsed: Double($0) * half, reduceMotion: false) }
        XCTAssertEqual(phases, [true, false, true, false, true, false], "lit, off, lit… once per half period")
        XCTAssertTrue(CRTSignalState.blinkLit(elapsed: half * 0.9, reduceMotion: false))
        XCTAssertFalse(CRTSignalState.blinkLit(elapsed: half * 1.1, reduceMotion: false))
        XCTAssertFalse(CRTSignalState.blinkLit(elapsed: half - 0.000_001, reduceMotion: false),
                       "a tick landing a hair early on a boundary still shows the new phase")
        for elapsed in stride(from: 0.0, to: 5, by: 0.13) {
            XCTAssertTrue(CRTSignalState.blinkLit(elapsed: elapsed, reduceMotion: true), "Reduce Motion: steady")
        }
        XCTAssertTrue(CRTSignalState.blinkLit(elapsed: .nan, reduceMotion: false))
    }

    /// The meter is lit only while recording, from the measured level.
    func testConsoleMeterIsDarkUnlessRecording() {
        for state in [CRTSignalState.standby, .processing, .speaking, .paused] {
            XCTAssertEqual(VoicePopover.meterLevel(signal: state, micLevel: 0.8), 0)
        }
        XCTAssertEqual(VoicePopover.meterLevel(signal: .recording, micLevel: 0.5), 0.5)
        XCTAssertEqual(VoicePopover.meterLevel(signal: .recording, micLevel: 3), 1)
        XCTAssertEqual(VoicePopover.meterLevel(signal: .recording, micLevel: .nan), 0)
    }

    // MARK: Misc

    func testStorageOmitsModelsAndSymlinksButIncludesHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Models"), withIntermediateDirectories: true)
        try Data(count: 7).write(to: root.appendingPathComponent("transcript-history.json"))
        try Data(count: 100).write(to: root.appendingPathComponent("Models/weight.bin"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"),
            withDestinationURL: root.appendingPathComponent("Models/weight.bin"))
        XCTAssertEqual(AppStorageUsage.bytes(at: root), 7)
    }

    // MARK: Vendored kit

    /// The copy in Sources/TicToolsTheme is the kit exactly as released: the
    /// same content hash `check_theme_kit_drift.py` computes (SHA-256 over
    /// every file's relative path and SHA-256, sorted, .DS_Store ignored).
    /// Never edit the copy; re-vendor a new kit version and update both pins.
    func testVendoredKitIsTheReleasedKit() throws {
        XCTAssertEqual(TicToolsThemeKit.version, "1.2.10")
        let kit = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/TicToolsTheme")
        guard let walker = FileManager.default.enumerator(at: kit, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return XCTFail("no kit at \(kit.path)")
        }
        var files: [String: String] = [:]
        for case let url as URL in walker where url.lastPathComponent != ".DS_Store" {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(kit.standardizedFileURL.path.count + 1))
            files[rel] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        var digest = SHA256()
        for rel in files.keys.sorted() { digest.update(data: Data("\(rel)\0\(files[rel]!)\n".utf8)) }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hash, "845de07694c98eb86c95bd2a4f66767bde2dcad156f6c2f6aaa62b932e90e7a7",
                       "Sources/TicToolsTheme differs from TicToolsTheme 1.2.10")
    }
}

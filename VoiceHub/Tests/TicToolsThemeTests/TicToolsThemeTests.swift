import AppKit
import CryptoKit
import SwiftUI
import XCTest
@_spi(Rendering) @testable import TicToolsTheme
@testable import VoiceCore // ThrowawayDefaults (#88)

final class ThemePreferencesTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        let throwaway = ThrowawayDefaults.make("TicToolsThemeTests")
        suite = throwaway.suite
        defaults = throwaway.defaults
    }

    override func tearDown() {
        defaults = nil
        ThrowawayDefaults.remove(suite)
    }

    func testFreshDefaultsAreRetroWithSweepOn() {
        let prefs = ThemePreferences.resolve(defaults: defaults)
        XCTAssertEqual(prefs.theme, .retro)
        XCTAssertTrue(prefs.crtSweepEnabled)
        XCTAssertEqual(ThemePreferences(), prefs)
        XCTAssertEqual(VisualTheme.defaultTheme, .retro)
        XCTAssertEqual(VisualTheme.defaultsKey, "visualTheme", "the key both apps already store under")
    }

    func testUnknownStoredThemeFallsBackToRetro() {
        for junk: Any in ["neon", "", "Standard", "RETRO", 1, true] {
            defaults.set(junk, forKey: VisualTheme.defaultsKey)
            XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).theme, .retro, "\(junk)")
        }
        XCTAssertEqual(VisualTheme(storedValue: nil), .retro)
        XCTAssertEqual(VisualTheme(storedValue: "blue"), .retro)
    }

    func testStoredChoicesAreRespected() {
        defaults.set("standard", forKey: VisualTheme.defaultsKey)
        defaults.set(false, forKey: ThemePreferences.sweepDefaultsKey)
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults),
                       ThemePreferences(theme: .standard, crtSweepEnabled: false))
        defaults.set("retro", forKey: VisualTheme.defaultsKey)
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).theme, .retro)
    }

    func testNonBooleanSweepValueFallsBackToOn() {
        defaults.set("off", forKey: ThemePreferences.sweepDefaultsKey)
        XCTAssertTrue(ThemePreferences.resolve(defaults: defaults).crtSweepEnabled)
    }

    func testSweepRunsOnlyInRetroWithSwitchOnAndReduceMotionOff() {
        for theme in VisualTheme.allCases {
            for enabled in [false, true] {
                for reduceMotion in [false, true] {
                    let expected = theme == .retro && enabled && !reduceMotion
                    XCTAssertEqual(ThemePreferences.effectiveSweep(theme: theme, crtSweepEnabled: enabled,
                                                                   reduceMotion: reduceMotion),
                                   expected, "\(theme) enabled=\(enabled) reduceMotion=\(reduceMotion)")
                }
            }
        }
        XCTAssertTrue(ThemePreferences().effectiveSweep(reduceMotion: false), "default: sweeping")
        XCTAssertFalse(ThemePreferences().effectiveSweep(reduceMotion: true), "Reduce Motion wins")
    }

    func testAppStorageReadsTheSameWayAsResolve() {
        // @AppStorage with a RawRepresentable falls back to its default value
        // for an unknown raw value, exactly like `resolve`.
        defaults.set("neon", forKey: VisualTheme.defaultsKey)
        let storage = AppStorage(wrappedValue: VisualTheme.defaultTheme, VisualTheme.defaultsKey, store: defaults)
        XCTAssertEqual(storage.wrappedValue, .retro)
    }

    // MARK: Accent colour (owner, 2026-10-04)

    func testAccentChoiceDefaultsToTheAppColour() {
        XCTAssertEqual(AccentChoice.defaultChoice, .app)
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).accentChoice, .app)
        XCTAssertEqual(ThemePreferences().accentChoice, .app)
        XCTAssertEqual(AccentChoice.allCases.map(\.title), ["App colour", "System accent"])
    }

    func testUnknownStoredAccentChoiceFallsBackToTheAppColour() {
        for junk: Any in ["blue", "", "System", "APP", 1, false] {
            defaults.set(junk, forKey: AccentChoice.defaultsKey)
            XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).accentChoice, .app, "\(junk)")
        }
        XCTAssertEqual(AccentChoice(storedValue: nil), .app)
        XCTAssertEqual(AccentChoice(storedValue: "purple"), .app)
    }

    func testStoredAccentChoiceIsRespectedAndPersists() {
        defaults.set(AccentChoice.system.rawValue, forKey: AccentChoice.defaultsKey)
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).accentChoice, .system)
        defaults.set(AccentChoice.app.rawValue, forKey: AccentChoice.defaultsKey)
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).accentChoice, .app)
        // What the Settings picker writes is what the root reads back.
        let storage = AppStorage(wrappedValue: AccentChoice.defaultChoice.rawValue, AccentChoice.defaultsKey, store: defaults)
        storage.wrappedValue = AccentChoice.system.rawValue
        XCTAssertEqual(defaults.string(forKey: AccentChoice.defaultsKey), "system")
        XCTAssertEqual(ThemePreferences.resolve(defaults: defaults).accentChoice, .system)
    }

    func testControlTintTruthTable() {
        for brand in TicToolsBrand.allApps {
            for choice in AccentChoice.allCases {
                XCTAssertEqual(ThemePreferences.controlTint(brand: brand, theme: .retro, accentChoice: choice),
                               brand.accentColor, "Retro always wears the app's colour")
            }
            XCTAssertEqual(ThemePreferences.controlTint(brand: brand, theme: .standard, accentChoice: .app),
                           brand.standardAccentColor)
            XCTAssertNil(ThemePreferences.controlTint(brand: brand, theme: .standard, accentChoice: .system),
                         "System accent leaves the system's tint")
        }
    }

    func testAccentPickerShowsTheChoiceOnlyWhereItActs() {
        typealias Section = AppearanceSettingsSection<EmptyView>
        XCTAssertEqual(Section.accentPickerShows(stored: nil, theme: .standard), .app)
        XCTAssertEqual(Section.accentPickerShows(stored: "junk", theme: .standard), .app)
        XCTAssertEqual(Section.accentPickerShows(stored: "system", theme: .standard), .system)
        XCTAssertEqual(Section.accentPickerShows(stored: "system", theme: .retro), .app,
                       "Retro always uses the app's colour, so it shows that")
    }
}

/// The Standard tint: the app's colour, darkened in light mode only where it
/// would vanish on white.
final class StandardAccentTests: XCTestCase {
    func testLightModeAccentHoldsThreeToOneOnWhite() {
        for brand in TicToolsBrand.allApps {
            let light = brand.standardAccent(dark: false)
            XCTAssertGreaterThanOrEqual(TicToolsBrand.contrast(light, .white), TicToolsBrand.standardLightContrast - 0.02,
                                        brand.id)
            // Same hue: a darker variant, never a different colour.
            XCTAssertEqual(light.hsl.h, brand.accent.hsl.h, accuracy: 3, brand.id)
            XCTAssertEqual(brand.standardAccent(dark: true), brand.accent, "dark mode keeps the accent (\(brand.id))")
        }
    }

    func testOnlyPaleAccentsAreDarkened() {
        XCTAssertEqual(TicToolsBrand.visualizer.standardAccent(dark: false), TicToolsBrand.visualizer.accent)
        XCTAssertEqual(TicToolsBrand.voiceHub.standardAccent(dark: false), TicToolsBrand.voiceHub.accent)
        XCTAssertNotEqual(TicToolsBrand.snippetBar.standardAccent(dark: false), TicToolsBrand.snippetBar.accent)
        XCTAssertNotEqual(TicToolsBrand.servicesHub.standardAccent(dark: false), TicToolsBrand.servicesHub.accent)
        // Darkened just to the threshold, not further.
        for brand in [TicToolsBrand.snippetBar, .servicesHub] {
            XCTAssertLessThan(TicToolsBrand.contrast(brand.standardAccent(dark: false), .white), 3.1, brand.id)
        }
    }

    func testContrastMatchesWCAGReferenceValues() {
        XCTAssertEqual(TicToolsBrand.contrast(.init(hex: 0x000000), .white), 21, accuracy: 0.01)
        XCTAssertEqual(TicToolsBrand.contrast(.init(hex: 0x777777), .white), 4.48, accuracy: 0.01)
        XCTAssertEqual(TicToolsBrand.contrast(.white, .white), 1, accuracy: 1e-9)
    }
}

final class BrandTests: XCTestCase {
    func testAccentPresets() {
        let expected: [(TicToolsBrand, String, String, String)] = [
            (.visualizer, "Visualizer", "VISUALIZER", "#E24BFF"),
            (.voiceHub, "Voice Hub", "VOICE-HUB", "#EE262E"),
            (.snippetBar, "Snippet Bar", "SNIPPET-BAR", "#39FF14"),
            (.servicesHub, "Services Hub", "SERVICES-HUB", "#FFE600"),
        ]
        XCTAssertEqual(TicToolsBrand.allApps, expected.map(\.0))
        for (brand, name, wordmark, accent) in expected {
            XCTAssertEqual(brand.name, name)
            XCTAssertEqual(brand.wordmark, wordmark)
            XCTAssertEqual(brand.accent.hex, accent)
        }
        XCTAssertEqual(Set(TicToolsBrand.allApps.map(\.id)).count, 4)
    }

    func testApprovedFadeShades() {
        // Owner-approved 2026-10-02: 80 / 50 / 22 % toward the #06050B floor.
        XCTAssertEqual(RetroTitlePixels.fadeKeep, [0.80, 0.50, 0.22])
        XCTAssertEqual(RetroTitlePixels.fade(RetroTitlePixels.teal).map(\.hex), ["#20BBCE", "#167785", "#0D3741"])
        XCTAssertEqual(TicToolsBrand.visualizer.accentFade.map(\.hex), ["#B63DCE", "#742885", "#361441"])
        XCTAssertEqual(TicToolsBrand.voiceHub.accentFade.map(\.hex), ["#C01F27", "#7A161D", "#390C13"])
        XCTAssertEqual(TicToolsBrand.snippetBar.accentFade.map(\.hex), ["#2FCD12", "#208210", "#113C0D"])
        XCTAssertEqual(TicToolsBrand.servicesHub.accentFade.map(\.hex), ["#CDB902", "#837606", "#3D3709"])
        // One point (a 1x pixel) per step at every scale: the 1x look on Retina too.
        XCTAssertEqual(RetroTitlePixels.stepOffset(0), 1)
        XCTAssertEqual(RetroTitlePixels.fadeReach, 3)
    }

    /// Owner (2026-11-10): one backdrop recipe for all four apps, only the
    /// accent changes. Each is Visualizer's shape, tint matched to the accent.
    func testAllAppsShareOneBackdropRecipe() {
        let base = CRTBackdropStyle.visualizer
        for brand in [TicToolsBrand.visualizer, .voiceHub, .snippetBar, .servicesHub] {
            let b = brand.backdrop
            XCTAssertEqual(b, .derived(accent: brand.accent, gain: brand.backdropGain), brand.id)
            XCTAssertEqual(b.washCenter, base.washCenter, brand.id)
            XCTAssertEqual(b.washRadius, base.washRadius, brand.id)
            XCTAssertEqual(b.coolWashOpacity, base.coolWashOpacity, accuracy: 1e-12, brand.id)
            XCTAssertEqual(b.vignetteOpacity, base.vignetteOpacity, brand.id)
            XCTAssertEqual(b.vignetteRadius, base.vignetteRadius, brand.id)
            XCTAssertEqual(b.grid, brand.accent, brand.id)
            XCTAssertEqual(brand.backdropGain, brand.id == TicToolsBrand.voiceHub.id ? 1 : 1.15, accuracy: 1e-12, brand.id)
        }
    }

    /// Same strength, only the accent changes: every app's wash and grid
    /// stand equally far from the floor (CIEDE2000) for the same gain.
    func testBackdropStrengthMatchesAcrossApps() {
        func wash(_ b: TicToolsBrand, _ g: Double) -> Double {
            CRTBackdropStyle.tintContrast(b.accent, opacity: CRTBackdropStyle.derived(accent: b.accent, gain: g).washOpacity) }
        XCTAssertEqual(CRTBackdropStyle.derived(accent: TicToolsBrand.visualizer.accent).washOpacity,
                       CRTBackdropStyle.visualizer.washOpacity, accuracy: 1e-9, "purple matched to itself")
        for brand in [TicToolsBrand.voiceHub, .snippetBar, .servicesHub] {
            XCTAssertEqual(wash(brand, 1), wash(.visualizer, 1), accuracy: 1e-6, brand.id)
        }
        XCTAssertLessThan(TicToolsBrand.snippetBar.backdrop.washOpacity, TicToolsBrand.visualizer.backdrop.washOpacity,
                          "green is brighter: less opacity")
    }

    /// Owner, 2026-10-04: a brighter, truer yellow (not mustard / gold),
    /// clearly apart from the orange "Pending" in both themes.
    func testServicesHubIsATrueYellowApartFromPending() {
        let yellow = TicToolsBrand.servicesHub.accent
        let hsl = yellow.hsl
        XCTAssertGreaterThanOrEqual(hsl.h, 50, "not gold / amber")
        XCTAssertLessThanOrEqual(hsl.h, 62, "not lime")
        XCTAssertEqual(hsl.s, 1, accuracy: 0.01)
        XCTAssertGreaterThan(TicToolsBrand.luma(yellow), TicToolsBrand.luma(RetroTitlePixels.Shade(hex: 0xFFD54A)),
                             "brighter than round 2's amber")
        XCTAssertGreaterThanOrEqual(ColorDistance.ciede2000(yellow, StatusTone.warning.retroShade), 20)
        XCTAssertGreaterThanOrEqual(ColorDistance.ciede2000(yellow, RetroTitlePixels.Shade(hex: 0xFF9F0A)), 20,
                                    "apart from system orange (Standard Pending)")
        XCTAssertEqual(TicToolsLogo.serverStack.palette["B"], yellow, "icon tint follows the accent")
    }

    /// Voice Hub's red label read dim on its own red-tinted fill: Retro
    /// accent text holds 7:1 on the floor, lifting only accents that need it.
    func testRetroAccentTextIsReadable() {
        for brand in TicToolsBrand.allApps {
            XCTAssertGreaterThanOrEqual(TicToolsBrand.contrast(brand.retroAccentText, RetroTitlePixels.floor),
                                        TicToolsBrand.retroTextContrast - 0.01, brand.id)
        }
        XCTAssertNotEqual(TicToolsBrand.voiceHub.retroAccentText, TicToolsBrand.voiceHub.accent)
        XCTAssertGreaterThan(TicToolsBrand.voiceHub.retroAccentText.r, TicToolsBrand.voiceHub.retroAccentText.g,
                             "still red")
        XCTAssertEqual(TicToolsBrand.snippetBar.retroAccentText, TicToolsBrand.snippetBar.accent)
        XCTAssertEqual(TicToolsBrand.servicesHub.retroAccentText, TicToolsBrand.servicesHub.accent)
    }

    func testWordmarkIsUpperCased() {
        let brand = TicToolsBrand(id: "x", name: "X Tool", wordmark: "x-tool",
                                  accent: RetroTitlePixels.Shade(hex: 0x123456))
        XCTAssertEqual(brand.wordmark, "X-TOOL")
    }

    func testStatusColoursAreSemanticAndNeverTheAccent() {
        XCTAssertEqual(StatusTone.good.color, .green)
        XCTAssertEqual(StatusTone.problem.color, .red)
        XCTAssertEqual(StatusTone.warning.color, .orange)
        XCTAssertEqual(StatusTone.off.color, .gray)
        for brand in TicToolsBrand.allApps {
            for tone in StatusTone.allCases {
                XCTAssertNotEqual(tone.color, brand.accentColor, "\(brand.id) \(tone)")
            }
        }
    }
}

@MainActor
final class PixelTitleTests: XCTestCase {
    func testBundledFontRegisters() {
        XCTAssertTrue(TicToolsPixelFont.isAvailable, "Press Start 2P should load from the kit's resource bundle")
        XCTAssertNotNil(NSFont(name: TicToolsPixelFont.postScriptName, size: 8))
    }

    func testEveryWordmarkDrawsWholePointBlocksInsideItsCells() throws {
        for brand in TicToolsBrand.allApps {
            let blocks = try XCTUnwrap(PixelTitleGeometry.blocks(for: brand.wordmark, fontPixel: 2))
            XCTAssertFalse(blocks.isEmpty, brand.id)
            let width = PixelTitleGeometry.width(for: brand.wordmark, fontPixel: 2)
            XCTAssertEqual(width, CGFloat(brand.wordmark.count * 16))
            for b in blocks {
                // Whole points (the approved hyphen sits at 5pt): crisp at 1x and 2x.
                for v in [b.x, b.y, b.w, b.h] { XCTAssertEqual(v, v.rounded(), brand.id) }
                XCTAssertGreaterThanOrEqual(b.x, 0)
                XCTAssertLessThanOrEqual(b.x + b.w, width)
                // Capitals fill the top 7 rows of the 8-row cell.
                XCTAssertLessThanOrEqual(b.y + b.h, 14, brand.id)
            }
        }
    }
}

@MainActor
final class ThemeRootRenderTests: XCTestCase {
    /// Plain content with no themed modifiers of its own: what an app looks
    /// like before the root is applied.
    private func sample() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Services").font(.headline)
            Text("Body copy in the system font.")
            Rectangle().fill(Color.accentColor).frame(width: 60, height: 8)
            Circle().fill(StatusTone.good.color).frame(width: 8, height: 8)
        }
        .padding(12)
        .frame(width: 240, height: 120)
    }

    private func pixels<V: View>(_ view: V) throws -> Data {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    func testStandardRootIsANoOp() throws {
        let bare = try pixels(sample())
        for brand in TicToolsBrand.allApps {
            let rooted = try pixels(sample().themeRoot(brand: brand, theme: .standard))
            XCTAssertEqual(bare, rooted, "Standard must draw exactly what the app draws without the kit (\(brand.id))")
        }
    }

    /// Native controls (switch, prominent button, menu picker) only draw in a
    /// real hosting view, so this pass covers the root's tint, colour scheme
    /// and font design too.
    func testStandardRootIsANoOpForNativeControls() throws {
        _ = NSApplication.shared
        func controls() -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Switch", isOn: .constant(true)).toggleStyle(.switch)
                Button("Prominent") {}.buttonStyle(.borderedProminent)
                Picker("Menu", selection: .constant(1)) { Text("One").tag(1) }.pickerStyle(.menu)
                Text("Body text")
            }
            .padding(12)
            .frame(width: 240, height: 140)
        }
        func host<V: View>(_ view: V) throws -> Data {
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 240, height: 140)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let bare = try host(controls())
        // "System accent": Standard draws exactly the bare controls.
        XCTAssertEqual(bare, try host(controls().themeRoot(brand: .snippetBar, theme: .standard, accentChoice: .system)))
        // "App colour" (the default): the same native controls, tinted with
        // the app's Standard accent and nothing else.
        let app = try host(controls().themeRoot(brand: .snippetBar, theme: .standard))
        XCTAssertNotEqual(bare, app, "the app's colour replaces the system blue")
        XCTAssertEqual(app, try host(controls().tint(TicToolsBrand.snippetBar.standardAccentColor)))
        XCTAssertNotEqual(bare, try host(controls().themeRoot(brand: .snippetBar, theme: .retro)))
    }

    func testStoredStandardRootIsANoOp() throws {
        let (defaults, suite) = ThrowawayDefaults.make("TicToolsThemeTests")
        defer { ThrowawayDefaults.remove(suite) }
        defaults.set("standard", forKey: VisualTheme.defaultsKey)
        let bare = try pixels(sample())
        let rooted = try pixels(sample().themeRoot(brand: .voiceHub).defaultAppStorage(defaults))
        XCTAssertEqual(bare, rooted)
    }

    func testRetroRootDrawsTheSkinAndDiffersPerBrand() throws {
        let bare = try pixels(sample())
        let purple = try pixels(sample().themeRoot(brand: .visualizer, theme: .retro, crtSweepEnabled: false))
        let green = try pixels(sample().themeRoot(brand: .snippetBar, theme: .retro, crtSweepEnabled: false))
        XCTAssertNotEqual(bare, purple)
        XCTAssertNotEqual(purple, green, "the accent tints the backdrop")
    }
}

/// Switching theme must keep every themed view's identity: no onAppear again,
/// no @State reset.
@MainActor
final class ThemeIdentityTests: XCTestCase {
    @Observable final class Model {
        var theme: VisualTheme = .retro
        var appeared = 0
        var disappeared = 0
        var stateTokens: Set<UUID> = []
    }

    struct Probe: View {
        let model: Model
        @State private var token = UUID()

        var body: some View {
            Text("probe")
                .onAppear {
                    model.appeared += 1
                    model.stateTokens.insert(token)
                }
                .onDisappear { model.disappeared += 1 }
        }
    }

    struct Screen: View {
        let model: Model

        var body: some View {
            VStack {
                TicToolsWordmark(brand: .voiceHub)
                Text("Heading").themedText(.heading)
                Probe(model: model).themedCard()
                Button("Go") {}.buttonStyle(.themedProminent)
                Toggle("Switch", isOn: .constant(true)).toggleStyle(.themedSwitch)
                ThemedMenuPicker("Menu", selection: .constant(0), options: [(0, "One"), (1, "Two")])
                ThemedSegmentedPicker("Seg", selection: .constant(0), options: [(0, "One"), (1, "Two")])
                ThemedSlider("Slider", value: .constant(0.5))
                ThemedMeter(value: 0.5)
                ThemedSectionHeader("Section", summary: "3 ready", isExpanded: .constant(true))
                ThemedListRow("Row", detail: "detail", isSelected: true)
                StatusBadge(.problem, "Error")
                AppearanceSettingsSection()
            }
            .themeRoot(brand: .voiceHub, theme: model.theme)
        }
    }

    func testSwitchingThemeKeepsViewIdentityAndState() throws {
        _ = NSApplication.shared
        let model = Model()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Screen(model: model))
        defer { window.close() }
        spin()
        XCTAssertEqual(model.appeared, 1)
        for theme in [VisualTheme.standard, .retro, .standard, .retro] {
            model.theme = theme
            spin()
        }
        XCTAssertEqual(model.appeared, 1, "a theme switch must not rebuild the content")
        XCTAssertEqual(model.disappeared, 0)
        XCTAssertEqual(model.stateTokens.count, 1)
    }

    private func spin() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }
}

// MARK: - Phase 1b (hardening)

@MainActor
final class TitleMatchesAppsTests: XCTestCase {
    func testFaceColoursAreTheAppsOwn() {
        // Visualizer ships #F6F3FF (RetroPalette.wordmarkFace), Voice Hub pure white.
        XCTAssertEqual(TicToolsBrand.visualizer.wordmarkFace.hex, "#F6F3FF")
        XCTAssertEqual(TicToolsBrand.voiceHub.wordmarkFace.hex, "#FFFFFF")
        XCTAssertEqual(TicToolsBrand.snippetBar.wordmarkFace.hex, "#FFFFFF")
        XCTAssertEqual(TicToolsBrand.servicesHub.wordmarkFace.hex, "#FFFFFF")
    }

    /// Canvas is committed on a later display pass. Capture only after the
    /// face is present and two consecutive frames agree, rather than assuming
    /// a fixed delay is enough on a busy builder.
    private func settledCapture(_ host: NSView, scale: CGFloat,
                                face: RetroTitlePixels.Shade) throws -> NSBitmapImageRep {
        let deadline = Date().addingTimeInterval(2)
        var previous: Data?
        while true {
            host.layoutSubtreeIfNeeded()
            let size = host.bounds.size
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                                                     pixelsWide: Int(size.width * scale),
                                                     pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let bytes = Data(bytes: try XCTUnwrap(rep.bitmapData), count: rep.bytesPerRow * rep.pixelsHigh)
            var faceIsPresent = false
            for y in 0..<rep.pixelsHigh where !faceIsPresent {
                for x in 0..<rep.pixelsWide {
                    var pixel = [Int](repeating: 0, count: 4)
                    rep.getPixel(&pixel, atX: x, y: y)
                    if abs(face.r - pixel[0]) <= 1 && abs(face.g - pixel[1]) <= 1
                        && abs(face.b - pixel[2]) <= 1 {
                        faceIsPresent = true
                        break
                    }
                }
            }
            if faceIsPresent, bytes == previous { return rep }
            previous = bytes
            guard Date() < deadline else {
                throw NSError(domain: "TicToolsThemeTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "wordmark Canvas did not settle"])
            }
            RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.01)))
        }
    }

    /// A real hosting view (the title is a Canvas inside a GeometryReader,
    /// which `ImageRenderer` leaves out), told its true display scale.
    private func rendered(_ brand: TicToolsBrand, scale: CGFloat) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let view = TicToolsWordmark(brand: brand)
            .padding(8)
            .themeRoot(brand: brand, theme: .retro, crtSweepEnabled: false)
            .environment(\.displayScale, scale)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        return try settledCapture(host, scale: scale, face: brand.wordmarkFace)
    }

    /// Every approved fade shade (teal left, accent right, 80/50/22 %) and the
    /// face appear exactly in the drawn title, for every accent at 1x and 2x.
    func testFadeShadesAndFacePresentForEveryAccentAtBothScales() throws {
        for brand in TicToolsBrand.allApps {
            for scale: CGFloat in [1, 2] {
                let rep = try rendered(brand, scale: scale)
                var found = Set<String>()
                let wanted = Set((RetroTitlePixels.fade(RetroTitlePixels.teal) + brand.accentFade + [brand.wordmarkFace]).map(\.hex))
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide {
                        // Raw stored values (the bitmap holds the drawn sRGB values).
                        var p = [Int](repeating: 0, count: 4)
                        rep.getPixel(&p, atX: x, y: y)
                        let s = RetroTitlePixels.Shade(r: p[0], g: p[1], b: p[2])
                        for hex in wanted where !found.contains(hex) {
                            let w = RetroTitlePixels.Shade(hex: Int(hex.dropFirst(), radix: 16)!)
                            if abs(w.r - s.r) <= 1 && abs(w.g - s.g) <= 1 && abs(w.b - s.b) <= 1 { found.insert(hex) }
                        }
                    }
                }
                XCTAssertEqual(found, wanted, "\(brand.id) @\(Int(scale))x missing \(wanted.subtracting(found).sorted())")
            }
        }
    }

    /// The title alone on the floor, in a Retro environment (no backdrop, so
    /// every pixel is the title's or the plain floor's).
    private func bareTitle(_ brand: TicToolsBrand, scale: CGFloat, offset: CGFloat) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let view = TicToolsWordmark(brand: brand)
            .padding(.leading, 7 + offset)
            .padding(.top, 5 + offset)
            .padding([.trailing, .bottom], 7)
            .frame(width: 260, height: 32, alignment: .topLeading)
            .background(CRTPalette.floor)
            .coordinateSpace(.named(RetroScanlines.space))
            .environment(\.visualTheme, .retro)
            .environment(\.displayScale, scale)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 32)
        return try settledCapture(host, scale: scale, face: brand.wordmarkFace)
    }

    /// Owner, 2026-10-04: the 1x look at every scale. The 2x title is the 1x
    /// title scaled up 2×2, pixel for pixel — same blocks, same fade widths,
    /// same scanline rows, no smoothing — for every app, also when layout puts
    /// it half a point off the grid.
    func testRetinaTitleIsAnExactTwoByTwoUpscaleOfOneX() throws {
        for brand in TicToolsBrand.allApps {
            for offset: CGFloat in [0, 0.5] {
                let one = try bareTitle(brand, scale: 1, offset: offset)
                let two = try bareTitle(brand, scale: 2, offset: offset)
                var differing = 0, titlePixels = 0
                for y in 0..<two.pixelsHigh {
                    for x in 0..<two.pixelsWide {
                        var p = [Int](repeating: 0, count: 4), q = [Int](repeating: 0, count: 4)
                        two.getPixel(&p, atX: x, y: y)
                        one.getPixel(&q, atX: x / 2, y: y / 2)
                        if max(abs(p[0] - q[0]), abs(p[1] - q[1]), abs(p[2] - q[2])) > 1 { differing += 1 }
                        if p[0] + p[1] + p[2] > 60 { titlePixels += 1 }
                    }
                }
                XCTAssertGreaterThan(titlePixels, 2000, "\(brand.id): the title drew")
                XCTAssertEqual(differing, 0, "\(brand.id) offset \(offset): 2x is not the 1x title scaled 2×2")
            }
        }
    }
}

@MainActor
final class SweepSwitchDisplayTests: XCTestCase {
    typealias Section = AppearanceSettingsSection<EmptyView>

    /// Open question 4: the switch shows the sweep's real state. Wherever it
    /// cannot take effect (Standard, Reduce Motion) it is disabled AND Off.
    func testSwitchShowsEffectiveStateAndIsDisabledWhereItCannotAct() {
        for theme in VisualTheme.allCases {
            for stored in [false, true] {
                for reduceMotion in [false, true] {
                    let enabled = Section.sweepSwitchEnabled(theme: theme, reduceMotion: reduceMotion)
                    let shown = Section.sweepSwitchShowsOn(stored: stored, theme: theme, reduceMotion: reduceMotion)
                    XCTAssertEqual(enabled, theme == .retro && !reduceMotion)
                    XCTAssertEqual(shown, theme == .retro && stored && !reduceMotion,
                                   "\(theme) stored=\(stored) rm=\(reduceMotion)")
                    if !enabled { XCTAssertFalse(shown, "a disabled switch never reads as on") }
                }
            }
        }
    }
}

final class StatusDistinctnessTests: XCTestCase {
    func testRetroStatusTonesStayApartFromEveryAccent() {
        for tone in StatusTone.allCases {
            for brand in TicToolsBrand.allApps {
                let d = ColorDistance.ciede2000(tone.retroShade, brand.accent)
                XCTAssertGreaterThanOrEqual(d, 12, "\(tone) vs \(brand.id) accent: ΔE00 \(d)")
            }
            // Also apart from the title's teal edge.
            XCTAssertGreaterThanOrEqual(ColorDistance.ciede2000(tone.retroShade, RetroTitlePixels.teal), 12, "\(tone)")
        }
        // The two close calls the owner named are clearly separated.
        XCTAssertGreaterThan(ColorDistance.ciede2000(StatusTone.good.retroShade, TicToolsBrand.snippetBar.accent),
                             ColorDistance.ciede2000(RetroTitlePixels.Shade(hex: 0x30D158), TicToolsBrand.snippetBar.accent))
        XCTAssertGreaterThan(ColorDistance.ciede2000(StatusTone.problem.retroShade, TicToolsBrand.voiceHub.accent),
                             ColorDistance.ciede2000(RetroTitlePixels.Shade(hex: 0xFF453A), TicToolsBrand.voiceHub.accent) * 2)
    }

    func testStatusTonesStayApartFromEachOther() {
        let tones = StatusTone.allCases
        for (i, a) in tones.enumerated() {
            for b in tones[(i + 1)...] {
                XCTAssertGreaterThanOrEqual(ColorDistance.ciede2000(a.retroShade, b.retroShade), 25, "\(a) vs \(b)")
            }
        }
    }

    func testEveryToneHasItsOwnShape() {
        XCTAssertEqual(Set(StatusTone.allCases.map(\.glyph)).count, StatusTone.allCases.count)
        XCTAssertEqual(Set(StatusTone.allCases.map(\.symbolName)).count, StatusTone.allCases.count)
        for tone in StatusTone.allCases {
            XCTAssertEqual(tone.glyph.count, 7)
            XCTAssertTrue(tone.glyph.allSatisfy { $0.count == 7 })
        }
    }

    func testColourDistanceMatchesReferenceValues() {
        // Sharma et al. CIEDE2000 test data use Lab input; check sRGB sanity instead.
        XCTAssertEqual(ColorDistance.ciede2000(.init(hex: 0x123456), .init(hex: 0x123456)), 0, accuracy: 1e-9)
        XCTAssertEqual(ColorDistance.ciede2000(.init(hex: 0x000000), .init(hex: 0xFFFFFF)), 100, accuracy: 0.5)
    }
}

final class LogoAndIconTests: XCTestCase {
    func testLogosAreWellFormed() {
        for logo in TicToolsBrand.allApps.map(\.logo) {
            XCTAssertEqual(logo.rows.count, 16, logo.id)
            XCTAssertTrue(logo.rows.allSatisfy { $0.count == 16 }, logo.id)
            XCTAssertEqual(logo.small.count, 16, logo.id)
            XCTAssertTrue(logo.small.allSatisfy { $0.count == 16 }, logo.id)
            XCTAssertEqual(logo.micro.count, 8, logo.id)
            XCTAssertTrue(logo.micro.allSatisfy { $0.count == 8 }, logo.id)
            for ch in (logo.rows + logo.small + logo.micro).joined() where ch != "." {
                XCTAssertNotNil(logo.palette[ch], "\(logo.id) uses undefined palette letter \(ch)")
            }
        }
        XCTAssertEqual(Set(TicToolsBrand.allApps.map(\.logo.id)).count, 4, "each app has its own logo")
    }

    func testBoardSpritesAreVerbatim() {
        // Identity board BLOB row 6 and MIC row 7 (the shipping icons' sprites).
        XCTAssertEqual(TicToolsLogo.blob.rows[6], "DLBEEEEBBEEEEBLD")
        XCTAssertEqual(TicToolsLogo.microphone.rows[7], "..D..DBBBBD..D..")
        XCTAssertEqual(TicToolsLogo.blob.palette["B"]?.hex, "#A855FF")
        XCTAssertEqual(TicToolsLogo.microphone.palette["D"]?.hex, "#FF2E4D")
    }

    func testIconsRenderAtEveryIconsetSize() throws {
        XCTAssertEqual(TicToolsIcon.iconsetFiles.count, 10)
        for brand in TicToolsBrand.allApps {
            for pixels in Set(TicToolsIcon.iconsetFiles.map(\.pixels)) {
                let image = try XCTUnwrap(TicToolsIcon.image(for: brand, pixels: pixels), "\(brand.id) \(pixels)")
                XCTAssertEqual(image.width, pixels)
                let rep = NSBitmapImageRep(cgImage: image)
                // Transparent corner (macOS icon grid margin), opaque body centre.
                XCTAssertEqual(rep.colorAt(x: 0, y: 0)?.alphaComponent ?? 1, 0, accuracy: 0.01, "\(brand.id) \(pixels)")
                XCTAssertEqual(rep.colorAt(x: pixels / 2, y: pixels / 2)?.alphaComponent ?? 0, 1, accuracy: 0.01)
            }
        }
    }

    /// Owner, 2026-10-04: the 16/32 px icons are a simplified variant — the
    /// simpler sprite, flat: no bloom, no colour split (the cyan / accent
    /// copies left and right of the sprite), no gloss.
    func testSmallIconsAreTheSimplifiedFlatVariant() throws {
        for brand in TicToolsBrand.allApps {
            XCTAssertNotEqual(brand.logo.small, brand.logo.rows, "\(brand.id) has its own small sprite")
            for pixels in [16, 32] {
                let image = try XCTUnwrap(TicToolsIcon.image(for: brand, pixels: pixels))
                let rep = NSBitmapImageRep(cgImage: image)
                var cyan = 0
                for y in 0..<pixels {
                    for x in 0..<pixels {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        // The split's board cyan #2EE6FF: no such pixel in a flat icon.
                        if c.redComponent < 0.35 && c.greenComponent > 0.7 && c.blueComponent > 0.85 { cyan += 1 }
                    }
                }
                XCTAssertEqual(cyan, 0, "\(brand.id) \(pixels)px: no colour fringing")
            }
        }
    }

    func testIconRenderingIsDeterministic() throws {
        let a = try XCTUnwrap(TicToolsIcon.image(for: .servicesHub, pixels: 256))
        let b = try XCTUnwrap(TicToolsIcon.image(for: .servicesHub, pixels: 256))
        XCTAssertEqual(NSBitmapImageRep(cgImage: a).representation(using: .png, properties: [:]),
                       NSBitmapImageRep(cgImage: b).representation(using: .png, properties: [:]))
    }

    func testDerivedIconHousingsAreAsDarkAsTheBoardOnes() {
        let board = [TicToolsIconTheme.visualizer, .voiceHub]
        for brand in [TicToolsBrand.snippetBar, .servicesHub] {
            let t = brand.iconTheme
            XCTAssertEqual(t.splitLeft, TicToolsIconTheme.boardCyan)
            XCTAssertEqual(t.splitRight, brand.accent)
            for (mine, theirs) in [(t.bezelTop, board.map(\.bezelTop)), (t.bezelBottom, board.map(\.bezelBottom)),
                                   (t.screen, board.map(\.screen))] {
                let lumas = theirs.map(TicToolsBrand.luma)
                XCTAssertGreaterThanOrEqual(TicToolsBrand.luma(mine), lumas.min()! - 0.01, brand.id)
                XCTAssertLessThanOrEqual(TicToolsBrand.luma(mine), lumas.max()! + 0.01, brand.id)
            }
        }
        XCTAssertEqual(TicToolsBrand.visualizer.iconTheme, .visualizer)
        XCTAssertEqual(TicToolsBrand.voiceHub.iconTheme, .voiceHub)
    }
}

/// Standard must stay the plain Mac look: every themed control draws exactly
/// the native control it stands for.
@MainActor
final class StandardControlsAreNativeTests: XCTestCase {
    private func host<V: View>(_ view: V, dark: Bool = false) throws -> Data {
        let host = NSHostingView(rootView: view.padding(12).frame(width: 300, height: 260, alignment: .topLeading))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 260)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testThemedControlsInStandardDrawTheNativeControls() throws {
        _ = NSApplication.shared
        let options = [(0, "One"), (1, "Two")]
        func themed() -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Switch", isOn: .constant(true)).toggleStyle(.themedSwitch)
                ThemedSegmentedPicker("Seg", selection: .constant(1), options: options)
                ThemedMenuPicker("Menu", selection: .constant(0), options: options)
                TextField("Field", text: .constant("text")).textFieldStyle(.themed)
                ThemedSlider("Slider", value: .constant(0.4))
                ThemedMeter(value: 0.6)
                Button("Delete", role: .destructive) {}.buttonStyle(.themed)
            }
            .themeRoot(brand: .servicesHub, theme: .standard)
        }
        func native() -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Switch", isOn: .constant(true)).toggleStyle(.switch)
                Picker("Seg", selection: .constant(1)) { ForEach(options, id: \.0) { Text($0.1).tag($0.0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Menu", selection: .constant(0)) { ForEach(options, id: \.0) { Text($0.1).tag($0.0) } }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                TextField("Field", text: .constant("text")).textFieldStyle(.roundedBorder)
                Slider(value: .constant(0.4)) { Text("Slider") }.labelsHidden()
                ProgressView(value: 0.6)
                Button("Delete", role: .destructive) {}.buttonStyle(.bordered)
            }
            .tint(TicToolsBrand.servicesHub.standardAccentColor)
        }
        for dark in [false, true] {
            XCTAssertEqual(try host(themed(), dark: dark), try host(native(), dark: dark), "dark=\(dark)")
        }
    }

    func testRetroControlsAreNotNative() throws {
        _ = NSApplication.shared
        func controls(_ theme: VisualTheme) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Switch", isOn: .constant(true)).toggleStyle(.themedSwitch)
                ThemedMenuPicker("Menu", selection: .constant(0), options: [(0, "One"), (1, "Two")])
            }
            .themeRoot(brand: .servicesHub, theme: theme, crtSweepEnabled: false)
        }
        XCTAssertNotEqual(try host(controls(.standard), dark: true), try host(controls(.retro), dark: true))
    }

    private func pixels<V: View>(_ view: V, size: CGSize) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
                                                 pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// Review defect: disabled switches must still read on vs off, and never
    /// show the accent.
    func testDisabledRetroSwitchesReadOnVersusOffWithoutTheAccent() throws {
        _ = NSApplication.shared
        func sw(_ on: Bool, enabled: Bool) throws -> NSBitmapImageRep {
            try pixels(PixelSwitch(isOn: on, enabled: enabled).environment(\.ticToolsBrand, .voiceHub)
                .background(CRTPalette.floor), size: CGSize(width: 30, height: 16))
        }
        let on = try sw(true, enabled: false), off = try sw(false, enabled: false)
        var differing = 0, brightOn = 0, brightOff = 0, accentLike = 0
        let accent = TicToolsBrand.voiceHub.accent
        for y in 0..<on.pixelsHigh {
            for x in 0..<on.pixelsWide {
                var p = [Int](repeating: 0, count: 4), q = [Int](repeating: 0, count: 4)
                on.getPixel(&p, atX: x, y: y)
                off.getPixel(&q, atX: x, y: y)
                if max(abs(p[0] - q[0]), abs(p[1] - q[1]), abs(p[2] - q[2])) > 40 { differing += 1 }
                if min(p[0], p[1], p[2]) > 170 { brightOn += 1 }
                if min(q[0], q[1], q[2]) > 170 { brightOff += 1 }
                for r in [p, q] where abs(r[0] - accent.r) < 40 && abs(r[1] - accent.g) < 40 && abs(r[2] - accent.b) < 40 {
                    accentLike += 1
                }
            }
        }
        XCTAssertGreaterThan(differing, 300, "disabled on and off must differ clearly, not by a few pixels")
        XCTAssertGreaterThan(brightOn, 150, "disabled ON keeps a light knob")
        XCTAssertEqual(brightOff, 0, "disabled OFF stays dim")
        XCTAssertEqual(accentLike, 0, "a disabled switch never shows the accent")
    }

    /// Review defect: the read-only (disabled) Retro field kept its text at
    /// half opacity; now its text stays light.
    func testDisabledRetroFieldTextStaysReadable() throws {
        _ = NSApplication.shared
        let field = TextField("Disabled", text: .constant("Read-only WWWW")).textFieldStyle(.themed).disabled(true)
            .padding(4)
            .themeRoot(brand: .visualizer, theme: .retro, crtSweepEnabled: false)
        let rep = try pixels(field, size: CGSize(width: 200, height: 36))
        var brightest = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                var p = [Int](repeating: 0, count: 4)
                rep.getPixel(&p, atX: x, y: y)
                brightest = max(brightest, min(p[0], p[1], p[2]))
            }
        }
        XCTAssertGreaterThan(brightest, 170, "read-only text must stay light on the dark glass")
    }
}

/// Keeps the drift check meaningful: the kit's content hash must equal
/// `scripts/theme-kit.lock` for the current version, so any kit edit fails
/// here until the version is bumped and the lock rewritten
/// (`scripts/check_theme_kit_drift.py --write-lock`). Same hash as the script.
final class KitLockTests: XCTestCase {
    func testLockMatchesKitVersionAndContent() throws {
        // A kit-only scratch package may symlink these exact sources/tests.
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let kit = root.appendingPathComponent("VoiceHub/Sources/TicToolsTheme")
        let lock = try String(contentsOf: root.appendingPathComponent("scripts/theme-kit.lock"), encoding: .utf8)
        var fields: [String: String] = [:]
        for line in lock.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        XCTAssertEqual(fields["version"], TicToolsThemeKit.version, "bump the lock with --write-lock")

        var entries: [String] = []
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: kit, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in enumerator where url.lastPathComponent != ".DS_Store" {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(kit.standardizedFileURL.path.count + 1))
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            entries.append("\(rel)\0\(digest)\n")
        }
        let whole = SHA256.hash(data: Data(entries.sorted { $0.split(separator: "\0")[0] < $1.split(separator: "\0")[0] }
            .joined().utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(whole, fields["hash"], "the kit changed: bump TicToolsThemeKit.version, then --write-lock")
    }
}

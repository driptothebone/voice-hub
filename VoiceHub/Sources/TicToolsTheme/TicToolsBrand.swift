import AppKit
import SwiftUI

/// What one suite app supplies to the kit: its name, the Retro wordmark
/// text, its accent colour and its pixel logo. Everything else (floor, grid,
/// scanlines, fade method, controls, icon housing) is shared. The header logo
/// is a view the app passes to `ThemedBrandHeader` (its own artwork; never an
/// SF Symbol as the app logo); `TicToolsPixelLogo` draws `logo` for it.
public struct TicToolsBrand: Hashable, Sendable, Identifiable {
    /// Stable identifier, e.g. "visualizer".
    public let id: String
    /// The plain name, shown in the system font in Standard and read by VoiceOver.
    public let name: String
    /// The Retro CRT title, drawn in Press Start 2P blocks. Upper-case letters,
    /// digits and "-" (the face is monospaced; "-" gets the stem-weight hyphen).
    public let wordmark: String
    /// The accent, an opaque sRGB colour: the wordmark's right-edge fade, the
    /// backdrop wash and grid, HUD brackets and the Retro control tint.
    public let accent: RetroTitlePixels.Shade
    /// The wordmark's opaque letter face. Pure white in Voice Hub and new
    /// apps; Visualizer ships `#F6F3FF` (its web `--text` lavender), so its
    /// preset keeps that.
    public let wordmarkFace: RetroTitlePixels.Shade
    /// The 16×16 pixel logo drawn on the CRT icon's screen and, small, in a
    /// Retro header.
    public let logo: TicToolsLogo
    /// Extra strength for the Retro backdrop tint (wash and grid). 1 for most
    /// apps: exactly as strong as Visualizer's (`CRTBackdropStyle.derived`).
    /// Services Hub's yellow gets 1.15, a bit stronger, so its glass reads
    /// yellow (owner, 2026-10-04).
    public let backdropGain: Double

    public init(id: String, name: String, wordmark: String, accent: RetroTitlePixels.Shade,
                wordmarkFace: RetroTitlePixels.Shade = CRTPalette.defaultWordmarkFace,
                logo: TicToolsLogo? = nil, backdropGain: Double = 1) {
        self.id = id
        self.name = name
        self.wordmark = wordmark.uppercased()
        self.accent = accent
        self.wordmarkFace = wordmarkFace
        self.logo = logo ?? .placeholder(accent: accent)
        self.backdropGain = backdropGain
    }

    /// The accent as a SwiftUI colour.
    public var accentColor: Color { accent.color }

    /// The accent Standard's native controls are tinted with (switches,
    /// prominent buttons, segmented and menu pickers, sliders, checkboxes):
    /// the accent itself in dark mode, and in light mode too when it holds
    /// 3:1 contrast against white (WCAG 2.2 1.4.11, non-text contrast).
    /// A paler accent (Snippet Bar's green, Services Hub's yellow) gets a
    /// darker light-mode variant of the same hue and saturation, darkened
    /// just to 3:1, so a switch track or checkbox stays visible on a white
    /// window. macOS picks the label colour on a tinted fill itself (dark
    /// text on yellow and green).
    public func standardAccent(dark: Bool) -> RetroTitlePixels.Shade {
        guard !dark, Self.contrast(accent, .white) < Self.standardLightContrast else { return accent }
        let hsl = accent.hsl
        var low = 0.0, high = hsl.l
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if Self.contrast(RetroTitlePixels.Shade(h: hsl.h, s: hsl.s, l: mid), .white) >= Self.standardLightContrast {
                low = mid
            } else {
                high = mid
            }
        }
        return RetroTitlePixels.Shade(h: hsl.h, s: hsl.s, l: low)
    }

    /// `standardAccent` as one colour that follows the view's appearance.
    public var standardAccentColor: Color {
        let light = standardAccent(dark: false), dark = standardAccent(dark: true)
        return Color(nsColor: NSColor(name: "suite.\(id).accent") { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(srgbRed: CGFloat((isDark ? dark : light).r) / 255,
                           green: CGFloat((isDark ? dark : light).g) / 255,
                           blue: CGFloat((isDark ? dark : light).b) / 255, alpha: 1)
        })
    }

    /// The accent as Retro TEXT (a prominent button's label, accent copy):
    /// the accent itself when it holds 7:1 against the floor, else mixed
    /// toward white just enough to reach it. Voice Hub's red #EE262E holds
    /// only 4.8:1, so its "Save" label read dim on its own red-tinted fill;
    /// Visualizer's purple (6.5:1) is lifted a touch; green and yellow are
    /// bright enough and stay unchanged.
    public var retroAccentText: RetroTitlePixels.Shade {
        let floor = RetroTitlePixels.floor
        guard Self.contrast(accent, floor) < Self.retroTextContrast else { return accent }
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if Self.contrast(accent.keeping(1 - mid, toward: .white), floor) >= Self.retroTextContrast {
                high = mid
            } else {
                low = mid
            }
        }
        return accent.keeping(1 - high, toward: .white)
    }

    /// The minimum contrast of `retroAccentText` against the Retro floor.
    public static let retroTextContrast = 7.0

    /// The minimum contrast of the light-mode Standard accent against white.
    public static let standardLightContrast = 3.0

    /// WCAG 2 contrast ratio of two opaque sRGB colours (1…21).
    public static func contrast(_ a: RetroTitlePixels.Shade, _ b: RetroTitlePixels.Shade) -> Double {
        func luminance(_ s: RetroTitlePixels.Shade) -> Double {
            func lin(_ c: Int) -> Double {
                let v = Double(c) / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(s.r) + 0.7152 * lin(s.g) + 0.0722 * lin(s.b)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// The accent's three wordmark fade shades, inner to outer.
    public var accentFade: [RetroTitlePixels.Shade] { RetroTitlePixels.fade(accent) }

    /// The Retro window background's values: Visualizer's and Voice Hub's
    /// own shipped backdrops, and Visualizer's shape in the accent for any
    /// other app (`CRTBackdropStyle.derived`).
    public var backdrop: CRTBackdropStyle {
        // Owner (2026-11-10): one recipe for all four apps, only the accent
        // differs. Visualizer's and Voice Hub's hand-set backdrops read
        // darker and flatter than Snippet Bar's and Services Hub's.
        .derived(accent: accent, gain: backdropGain)
    }

    static let referenceAccent = RetroTitlePixels.Shade(hex: 0xE24BFF)

    static func luma(_ s: RetroTitlePixels.Shade) -> Double {
        (0.2126 * Double(s.r) + 0.7152 * Double(s.g) + 0.0722 * Double(s.b)) / 255
    }
}

public extension TicToolsBrand {
    // Accents from the identity board ROUND2-TITLE-SPEC (2026-09-29); Snippet
    // Bar's green is #39FF14 (the older #22E37A read as teal).

    /// Visualizer: chrome purple #E24BFF.
    /// Its face is `#F6F3FF`, as Visualizer ships it.
    static let visualizer = TicToolsBrand(id: "visualizer", name: "Visualizer", wordmark: "VISUALIZER",
                                          accent: RetroTitlePixels.Shade(hex: 0xE24BFF),
                                          wordmarkFace: RetroTitlePixels.Shade(hex: 0xF6F3FF),
                                          logo: .blob, backdropGain: 1.15)
    /// Voice Hub: coral red #EE262E.
    static let voiceHub = TicToolsBrand(id: "voice-hub", name: "Voice Hub", wordmark: "VOICE-HUB",
                                        accent: RetroTitlePixels.Shade(hex: 0xEE262E), logo: .microphone)
    /// Snippet Bar: phosphor green #39FF14.
    static let snippetBar = TicToolsBrand(id: "snippet-bar", name: "Snippet Bar", wordmark: "SNIPPET-BAR",
                                          accent: RetroTitlePixels.Shade(hex: 0x39FF14), logo: .clipboard,
                                          backdropGain: 1.15)
    /// Services Hub: true yellow #FFE600 (owner, 2026-10-04: brighter and
    /// truer than round 2's amber #FFD54A, which read as mustard), with a
    /// slightly stronger backdrop tint so its glass reads yellow too.
    static let servicesHub = TicToolsBrand(id: "services-hub", name: "Services Hub", wordmark: "SERVICES-HUB",
                                           accent: RetroTitlePixels.Shade(hex: 0xFFE600), logo: .serverStack,
                                           backdropGain: 1.15)

    /// The four apps, in suite order.
    static let allApps: [TicToolsBrand] = [.visualizer, .voiceHub, .snippetBar, .servicesHub]
}

/// The values of one app's Retro window background (`CRTBackdropView`): a
/// soft accent wash from the top-left fading back to the black floor, an
/// optional teal counter-wash from the bottom-right, the 24pt cell grid and
/// the vignette. Opacities apply to the accent / the grid shade / black.
public struct CRTBackdropStyle: Hashable, Sendable {
    public var washOpacity: Double
    public var washCenter: UnitPoint
    public var washRadius: CGFloat
    /// The teal wash from the bottom-right (radius 380pt); 0 = none.
    public var coolWashOpacity: Double
    public var grid: RetroTitlePixels.Shade
    public var gridOpacity: Double
    public var vignetteOpacity: Double
    public var vignetteRadius: CGFloat

    public init(washOpacity: Double, washCenter: UnitPoint, washRadius: CGFloat, coolWashOpacity: Double,
                grid: RetroTitlePixels.Shade, gridOpacity: Double, vignetteOpacity: Double, vignetteRadius: CGFloat) {
        self.washOpacity = washOpacity
        self.washCenter = washCenter
        self.washRadius = washRadius
        self.coolWashOpacity = coolWashOpacity
        self.grid = grid
        self.gridOpacity = gridOpacity
        self.vignetteOpacity = vignetteOpacity
        self.vignetteRadius = vignetteRadius
    }

    /// Visualizer's `RetroBackdrop` (s125), value for value: chrome #E24BFF
    /// at 10 % from (0.08, −0.08) over 420pt, teal (the 0.55 aberration) at
    /// 10 % from the bottom-right, violet grid #938AFF at 7 %, vignette 55 %
    /// over 560pt.
    public static let visualizer = CRTBackdropStyle(
        washOpacity: 0.10, washCenter: UnitPoint(x: 0.08, y: -0.08), washRadius: 420, coolWashOpacity: 0.055,
        grid: RetroTitlePixels.Shade(hex: 0x938AFF), gridOpacity: 0.07, vignetteOpacity: 0.55, vignetteRadius: 560)

    /// Voice Hub's `CRTBackdrop`, value for value: app accent #EE262E at 7 %
    /// from the top-left corner over 360pt, no teal wash, dark-red grid
    /// #782228 at 16 %, vignette 50 % over 520pt.
    public static let voiceHub = CRTBackdropStyle(
        washOpacity: 0.07, washCenter: .topLeading, washRadius: 360, coolWashOpacity: 0,
        grid: RetroTitlePixels.Shade(hex: 0x782228), gridOpacity: 0.16, vignetteOpacity: 0.50, vignetteRadius: 520)

    /// A new app: Visualizer's shape, with the accent as wash and grid, each
    /// exactly as strong as Visualizer's (Addendum 7, owner, 2026-10-04:
    /// same strength, only the accent changes). "As strong" = it stands as far
    /// from the floor (CIEDE2000) as Visualizer's purple wash at 10 % and its
    /// violet grid at 7 %; a brighter accent therefore gets less opacity.
    /// `gain` scales both on top (Services Hub: a bit stronger).
    public static func derived(accent: RetroTitlePixels.Shade, gain: Double = 1) -> CRTBackdropStyle {
        var style = CRTBackdropStyle.visualizer
        style.washOpacity = matchedOpacity(accent, like: TicToolsBrand.referenceAccent, at: visualizer.washOpacity) * gain
        style.grid = accent
        style.gridOpacity = matchedOpacity(accent, like: visualizer.grid, at: visualizer.gridOpacity) * gain
        return style
    }

    /// The opacity at which `shade` over the floor stands as far from the
    /// floor as `reference` does at `opacity`.
    static func matchedOpacity(_ shade: RetroTitlePixels.Shade, like reference: RetroTitlePixels.Shade,
                               at opacity: Double) -> Double {
        let target = tintContrast(reference, opacity: opacity)
        var (low, high) = (0.0, 3 * opacity)
        for _ in 0..<50 {
            let mid = (low + high) / 2
            if tintContrast(shade, opacity: mid) < target { low = mid } else { high = mid }
        }
        return (low + high) / 2
    }

    /// CIEDE2000 between the floor and `shade` over it at `opacity`
    /// (unrounded, so the match does not snap to 8-bit steps).
    public static func tintContrast(_ shade: RetroTitlePixels.Shade, opacity: Double) -> Double {
        let floor = RetroTitlePixels.floor
        func mix(_ c: Int, _ f: Int) -> Double { Double(f) + Double(c - f) * opacity }
        return ColorDistance.ciede2000(lab: ColorDistance.lab(floor),
                                       ColorDistance.lab(r: mix(shade.r, floor.r), g: mix(shade.g, floor.g),
                                                         b: mix(shade.b, floor.b)))
    }
}

public extension RetroTitlePixels.Shade {
    static let white = RetroTitlePixels.Shade(hex: 0xFFFFFF)

    /// The shade as an opaque sRGB SwiftUI colour.
    var color: Color { Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255) }
}

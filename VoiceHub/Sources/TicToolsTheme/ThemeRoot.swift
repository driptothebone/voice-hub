import AppKit
import SwiftUI

// MARK: - Backdrop and glass

/// The Retro window background: the floor, a soft wash of the app's accent
/// from the top-left fading back to black, a cool teal counter-wash from the
/// bottom-right, the faint 24pt cell grid and the vignette. Every value comes
/// from the brand's `CRTBackdropStyle` (Visualizer and Voice Hub: exactly
/// their shipped backdrops). Static, drawn once per size, never interactive.
/// `themeRoot` lays it behind Retro content; use it directly only to show an
/// app's backdrop inside another surface (the style sheet's app rows).
///
/// The three gradient radii are drawn for a surface of at least
/// `radiusReferenceSize`; a smaller one (a menu-bar popover) scales them by
/// `radiusScale(for:)`, so its corners reach the same dark floor instead of
/// sitting inside the accent wash with the vignette never starting
/// (visualizer #118). At or above the reference size the factor is exactly 1
/// and the backdrop is the shipped one, pixel for pixel. The grid keeps its
/// 24pt cell at every size.
public struct CRTBackdropView: View {
    private let brand: TicToolsBrand

    public init(brand: TicToolsBrand) { self.brand = brand }

    /// The smallest surface that keeps the full radii (a dashboard window).
    public static let radiusReferenceSize = CGSize(width: 660, height: 330)

    /// The factor on the wash, cool-wash and vignette radii for a surface of
    /// `size`: `min(1, min(width / 660, height / 330))`. Never above 1, so
    /// large surfaces are unchanged; an empty or unmeasured size keeps 1.
    public static func radiusScale(for size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return 1 }
        return min(1, min(size.width / radiusReferenceSize.width, size.height / radiusReferenceSize.height))
    }

    public var body: some View {
        GeometryReader { proxy in
            backdrop(scale: Self.radiusScale(for: proxy.size))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func backdrop(scale: CGFloat) -> some View {
        let style = brand.backdrop
        return ZStack {
            CRTPalette.floor
            // The accent wash from the top-left.
            RadialGradient(colors: [brand.accentColor.opacity(style.washOpacity), .clear],
                           center: style.washCenter, startRadius: 0, endRadius: style.washRadius * scale)
            // The cool wash from the bottom-right in the suite's shared teal.
            if style.coolWashOpacity > 0 {
                RadialGradient(colors: [CRTPalette.teal.opacity(style.coolWashOpacity), .clear],
                               center: UnitPoint(x: 1.0, y: 1.08), startRadius: 0, endRadius: 380 * scale)
            }
            Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                let step: CGFloat = 24
                var grid = Path()
                var x: CGFloat = 0
                while x <= size.width {
                    grid.addRect(CGRect(x: x, y: 0, width: 1, height: size.height))
                    x += step
                }
                var y: CGFloat = 0
                while y <= size.height {
                    grid.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                    y += step
                }
                context.fill(grid, with: .color(style.grid.color.opacity(style.gridOpacity)))
            }
            // Vignette: the floor pools darker toward the glass edge.
            RadialGradient(colors: [.clear, .clear, Color.black.opacity(style.vignetteOpacity)],
                           center: .center, startRadius: 0, endRadius: style.vignetteRadius * scale)
        }
    }
}

/// Frames the glass must NOT draw over (a web view that paints its own CRT,
/// like Visualizer's Blob World; double scanlines would moiré).
struct CRTGlassExclusionKey: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

/// The CRT "glass" OVER the content: scanlines and, when allowed, the
/// refresh sweep. Never takes input; carves out any excluded frame.
private struct CRTGlass: View {
    let sweeps: Bool
    let exclusions: [CGRect]

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.ticToolsSweepPreviewProgress) private var previewProgress

    var body: some View {
        ZStack {
            Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                var lines = Path()
                for y in RetroScanlines.rows(originY: 0, height: Double(size.height)) {
                    lines.addRect(CGRect(x: 0, y: CGFloat(y), width: size.width,
                                         height: CGFloat(RetroScanlines.thickness)))
                }
                context.fill(lines, with: .color(Color.black.opacity(RetroScanlines.glassOpacity)))
            }
            if sweeps {
                if let previewProgress {
                    CRTSweepBand(progress: previewProgress)
                } else if controlActiveState == .key {
                    // Animates only in the key window: a background or hidden
                    // window gets a static screen, no timeline, no redraws
                    // (Visualizer resource audit F-111).
                    CRTSweep()
                }
            }
        }
        .mask {
            ZStack(alignment: .topLeading) {
                Rectangle()
                ForEach(Array(exclusions.enumerated()), id: \.offset) { _, rect in
                    Rectangle()
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The CRT refresh sweep: a soft phosphor band drifting down the glass (9s
/// travel, 2.6s rest), on a sparse schedule — 20 ticks/s while travelling, ONE
/// tick for the whole rest, and 1/s when the system asks for low frequency.
private struct CRTSweep: View {
    var body: some View {
        TimelineView(CRTSweepSchedule()) { timeline in
            if let progress = RetroSweepTiming.progress(at: timeline.date) {
                CRTSweepBand(progress: progress)
            }
        }
    }
}

private struct CRTSweepBand: View {
    static let height: CGFloat = 90
    let progress: Double

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(colors: [.clear, CRTPalette.phosphor.opacity(0.05), .clear],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: Self.height)
                .offset(y: -Self.height + (proxy.size.height + Self.height) * CGFloat(progress))
                .blendMode(.plusLighter)
        }
    }
}

private struct CRTSweepSchedule: TimelineSchedule {
    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(upcoming: startDate, lowFrequency: mode == .lowFrequency)
    }

    struct Entries: Sequence, IteratorProtocol {
        var upcoming: Date
        let lowFrequency: Bool

        mutating func next() -> Date? {
            let current = upcoming
            upcoming = RetroSweepTiming.nextEntry(after: current, lowFrequency: lowFrequency)
            return current
        }
    }
}

// MARK: - Root

private struct ThemeRootModifier: ViewModifier {
    let brand: TicToolsBrand
    let theme: VisualTheme
    let sweepEnabled: Bool
    let accentChoice: AccentChoice
    let allowsSweep: Bool

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.ticToolsReduceMotionOverride) private var reduceMotionOverride

    func body(content: Content) -> some View {
        let retro = theme.isRetro
        let sweeps = allowsSweep && ThemePreferences.effectiveSweep(
            theme: theme, crtSweepEnabled: sweepEnabled,
            reduceMotion: reduceMotionOverride ?? systemReduceMotion)
        content
            .coordinateSpace(.named(RetroScanlines.space))
            .environment(\.visualTheme, theme)
            .environment(\.ticToolsBrand, brand)
            .environment(\.ticToolsAccentChoice, accentChoice)
            .fontDesign(retro ? .monospaced : nil)
            .tint(ThemePreferences.controlTint(brand: brand, theme: theme, accentChoice: accentChoice))
            .background {
                if retro {
                    CRTBackdropView(brand: brand)
                }
            }
            .overlayPreferenceValue(CRTGlassExclusionKey.self) { anchors in
                if retro {
                    GeometryReader { proxy in
                        CRTGlass(sweeps: sweeps, exclusions: anchors.map { proxy[$0] })
                    }
                }
            }
            .preferredColorScheme(retro ? .dark : nil)
    }
}

/// Reads the stored settings (the view's `defaultAppStorage`) and applies them.
private struct StoredThemeRootModifier: ViewModifier {
    let brand: TicToolsBrand
    let allowsSweep: Bool
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme
    @AppStorage(ThemePreferences.sweepDefaultsKey) private var sweepEnabled = ThemePreferences.sweepDefault
    @AppStorage(AccentChoice.defaultsKey) private var accentRaw = AccentChoice.defaultChoice.rawValue

    func body(content: Content) -> some View {
        content.modifier(ThemeRootModifier(brand: brand, theme: theme, sweepEnabled: sweepEnabled,
                                           accentChoice: AccentChoice(storedValue: accentRaw),
                                           allowsSweep: allowsSweep))
    }
}

public extension View {
    /// Installs the suite theme at a surface's root (a window, a popover),
    /// following the stored settings: `VisualTheme.defaultsKey` (default Retro),
    /// `ThemePreferences.sweepDefaultsKey` (default on) and
    /// `AccentChoice.defaultsKey` (default the app's colour).
    ///
    /// Retro lays the floor, grid and vignette behind the content and the
    /// scanline glass (+ the refresh sweep) over it, all non-interactive;
    /// sets the monospaced body design, the accent tint and dark mode.
    /// Standard draws nothing and keeps every native control; it only tints
    /// them with the app's colour (`TicToolsBrand.standardAccent`), or leaves
    /// the system accent when the owner chose "System accent".
    /// `allowsSweep: false` keeps a surface still (e.g. a small popover)
    /// whatever the setting says.
    func themeRoot(brand: TicToolsBrand, allowsSweep: Bool = true) -> some View {
        modifier(StoredThemeRootModifier(brand: brand, allowsSweep: allowsSweep))
    }

    /// The same root with explicit values (previews, tests, an app that keeps
    /// its own settings model).
    func themeRoot(brand: TicToolsBrand, theme: VisualTheme, crtSweepEnabled: Bool = ThemePreferences.sweepDefault,
                   accentChoice: AccentChoice = .defaultChoice, allowsSweep: Bool = true) -> some View {
        modifier(ThemeRootModifier(brand: brand, theme: theme, sweepEnabled: crtSweepEnabled,
                                   accentChoice: accentChoice, allowsSweep: allowsSweep))
    }

    /// Marks a region the CRT glass must not cover (a view with its own CRT).
    func crtGlassExclusion() -> some View {
        anchorPreference(key: CRTGlassExclusionKey.self, value: .bounds) { [$0] }
    }
}

// MARK: - Window chrome

/// Retro: the system title bar read as a grey slab above the CRT header
/// (owner screenshots, Visualizer s125 / Voice Hub S59), so it goes
/// transparent over the floor colour with its title hidden; the window keeps
/// its title for the Window menu, Mission Control and VoiceOver. Standard
/// restores the system defaults. Put it in the window's content background.
public struct ThemedWindowChrome: NSViewRepresentable {
    let theme: VisualTheme

    public init(theme: VisualTheme) { self.theme = theme }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        apply(to: view)
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) { apply(to: nsView) }

    private func apply(to view: NSView) {
        let retro = theme.isRetro
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = retro
            window.titleVisibility = retro ? .hidden : .visible
            window.titlebarSeparatorStyle = retro ? .none : .automatic
            window.backgroundColor = retro ? NSColor(CRTPalette.floor) : .windowBackgroundColor
        }
    }
}

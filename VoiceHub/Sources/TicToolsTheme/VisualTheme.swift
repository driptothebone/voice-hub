import SwiftUI

/// The suite's two skins. Retro CRT is the brand and the default; Standard is
/// the plain macOS look.
public enum VisualTheme: String, CaseIterable, Identifiable, Sendable {
    case standard
    case retro

    /// The one defaults key every suite app stores the choice under (the
    /// key Visualizer and Voice Hub already use, so adoption keeps the
    /// owner's existing choice).
    public static let defaultsKey = "visualTheme"
    public static let defaultTheme: VisualTheme = .retro

    public var id: String { rawValue }
    public var isRetro: Bool { self == .retro }

    public var title: String {
        switch self {
        case .standard: return "Standard"
        case .retro: return "Retro CRT"
        }
    }

    public var detail: String {
        switch self {
        case .standard: return "The standard macOS look."
        case .retro: return "Neon CRT: dark glass, grid, scanlines, pixel headings."
        }
    }

    /// A stored raw value, read leniently: anything unknown (or missing) is Retro.
    public init(storedValue: String?) {
        self = storedValue.flatMap(VisualTheme.init(rawValue:)) ?? .defaultTheme
    }
}

/// Settings › Appearance › "Accent colour": what Standard's native controls
/// are tinted with. Retro always wears the app's colour (it is the brand).
public enum AccentChoice: String, CaseIterable, Identifiable, Sendable {
    /// The app's own colour (`TicToolsBrand.standardAccent`). The default.
    case app
    /// The accent chosen in macOS System Settings › Appearance.
    case system

    public static let defaultsKey = "accentColour"
    public static let defaultChoice: AccentChoice = .app

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .app: return "App colour"
        case .system: return "System accent"
        }
    }

    /// A stored raw value, read leniently: anything unknown (or missing) is
    /// the app's colour.
    public init(storedValue: String?) {
        self = storedValue.flatMap(AccentChoice.init(rawValue:)) ?? .defaultChoice
    }
}

/// The theme settings as stored, plus the one rule that decides whether the
/// CRT refresh sweep runs.
public struct ThemePreferences: Equatable, Sendable {
    /// "CRT refresh sweep" switch. Default ON; only has an effect in Retro.
    public static let sweepDefaultsKey = "crtSweepEnabled"
    public static let sweepDefault = true

    public var theme: VisualTheme
    public var crtSweepEnabled: Bool
    public var accentChoice: AccentChoice

    public init(theme: VisualTheme = .defaultTheme, crtSweepEnabled: Bool = ThemePreferences.sweepDefault,
                accentChoice: AccentChoice = .defaultChoice) {
        self.theme = theme
        self.crtSweepEnabled = crtSweepEnabled
        self.accentChoice = accentChoice
    }

    /// Reads the settings; a missing or unknown theme is Retro, a missing or
    /// non-boolean sweep value is ON, a missing or unknown accent choice is
    /// the app's colour.
    public static func resolve(defaults: UserDefaults = .standard) -> ThemePreferences {
        ThemePreferences(
            theme: VisualTheme(storedValue: defaults.object(forKey: VisualTheme.defaultsKey) as? String),
            crtSweepEnabled: defaults.object(forKey: sweepDefaultsKey) as? Bool ?? sweepDefault,
            accentChoice: AccentChoice(storedValue: defaults.object(forKey: AccentChoice.defaultsKey) as? String)
        )
    }

    /// The tint for native controls under the root: the app's colour in Retro;
    /// in Standard the app's Standard accent, or nil (the system accent) when
    /// the owner chose "System accent".
    public static func controlTint(brand: TicToolsBrand, theme: VisualTheme, accentChoice: AccentChoice) -> Color? {
        if theme.isRetro { return brand.accentColor }
        return accentChoice == .app ? brand.standardAccentColor : nil
    }

    /// The sweep runs only in Retro, with the switch on, and never while macOS
    /// Reduce Motion is on.
    public static func effectiveSweep(theme: VisualTheme, crtSweepEnabled: Bool, reduceMotion: Bool) -> Bool {
        theme.isRetro && crtSweepEnabled && !reduceMotion
    }

    public func effectiveSweep(reduceMotion: Bool) -> Bool {
        Self.effectiveSweep(theme: theme, crtSweepEnabled: crtSweepEnabled, reduceMotion: reduceMotion)
    }
}

// MARK: - Environment

private struct VisualThemeKey: EnvironmentKey {
    static let defaultValue: VisualTheme = .defaultTheme
}

private struct TicToolsBrandKey: EnvironmentKey {
    static let defaultValue: TicToolsBrand = .visualizer
}

private struct AccentChoiceKey: EnvironmentKey {
    static let defaultValue: AccentChoice = .defaultChoice
}

private struct ReduceMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct SweepPreviewProgressKey: EnvironmentKey {
    static let defaultValue: Double? = nil
}

extension EnvironmentValues {
    /// The active skin, set at each surface's root by `themeRoot`.
    public var visualTheme: VisualTheme {
        get { self[VisualThemeKey.self] }
        set { self[VisualThemeKey.self] = newValue }
    }

    /// The app's brand, set at each surface's root by `themeRoot`.
    public var ticToolsBrand: TicToolsBrand {
        get { self[TicToolsBrandKey.self] }
        set { self[TicToolsBrandKey.self] = newValue }
    }

    /// The owner's "Accent colour" choice, set at each surface's root by
    /// `themeRoot`, for kit views that draw an accent themselves in Standard
    /// (a selected list row). Native controls follow the root's tint.
    public var ticToolsAccentChoice: AccentChoice {
        get { self[AccentChoiceKey.self] }
        set { self[AccentChoiceKey.self] = newValue }
    }

    /// Render/test hook: stands in for the system's Reduce Motion (which
    /// SwiftUI only lets us read). nil = follow the system.
    @_spi(Rendering) public var ticToolsReduceMotionOverride: Bool? {
        get { self[ReduceMotionOverrideKey.self] }
        set { self[ReduceMotionOverrideKey.self] = newValue }
    }

    /// Render/test hook: draws the sweep band frozen at this progress (0...1)
    /// instead of animating it. nil = animate.
    @_spi(Rendering) public var ticToolsSweepPreviewProgress: Double? {
        get { self[SweepPreviewProgressKey.self] }
        set { self[SweepPreviewProgressKey.self] = newValue }
    }
}

extension EnvironmentValues {
    /// Reduce Motion as the kit sees it: the render override, else the system.
    var effectiveReduceMotion: Bool { ticToolsReduceMotionOverride ?? accessibilityReduceMotion }
}

import SwiftUI

/// The shared Retro CRT tokens (Visualizer's `RetroPalette`, mirroring the web
/// dashboard's `:root`). Per-app colour comes only from `TicToolsBrand.accent`.
public enum CRTPalette {
    /// #06050B: the floor every surface and every wordmark fade step sits on.
    public static let floor = RetroTitlePixels.floor.color
    /// A raised surface over the grid.
    public static let panel = Color(red: 12 / 255, green: 10 / 255, blue: 20 / 255).opacity(0.72)
    /// #231D38: hairlines.
    public static let line = Color(red: 35 / 255, green: 29 / 255, blue: 56 / 255)
    /// #26E8FF: the wordmark's left edge in every app, and the cool backdrop wash.
    public static let teal = RetroTitlePixels.teal.color
    /// The default wordmark letter face: opaque pure white (Voice Hub, round-2
    /// spec), so the fade copies under it show only at the edges. A brand can
    /// override it (`TicToolsBrand.wordmarkFace`; Visualizer ships `#F6F3FF`).
    public static let defaultWordmarkFace = RetroTitlePixels.Shade(hex: 0xFFFFFF)
    /// Blob World's phosphor sweep band (rgb 126,244,210).
    public static let phosphor = Color(red: 126 / 255, green: 244 / 255, blue: 210 / 255)
    /// #605877: control borders (Voice Hub's CRT buttons), brighter than `line`.
    public static let controlLine = Color(red: 96 / 255, green: 88 / 255, blue: 119 / 255)
    /// Legible secondary copy over the dark glass (Voice Hub; system
    /// tertiary is too faint there).
    public static let muted = Color(red: 218 / 255, green: 218 / 255, blue: 229 / 255)
    /// Tertiary copy and disabled labels over the glass: still readable,
    /// clearly quieter than `muted`.
    public static let dim = Color(red: 142 / 255, green: 138 / 255, blue: 163 / 255)
    /// The opaque floor under a floating panel (menus, tooltips): the floor at 97 %.
    public static let overlay = RetroTitlePixels.floor.color.opacity(0.97)
}



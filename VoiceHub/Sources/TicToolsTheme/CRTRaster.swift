import Foundation

/// The Retro CRT scanline raster (Visualizer s125 glass; wordmark lines owner,
/// 2026-09-28), identical in Visualizer and Voice Hub.
///
/// One 1pt dark row every 3pt, starting 1pt down, in the coordinates of the
/// theme root that draws the glass. The glass dims every row by 20% over the
/// whole surface; the wordmark darkens the SAME rows again on its letter faces
/// only, so its lines continue the screen's raster instead of adding a second
/// pattern at another phase (two phases read as blur).
public enum RetroScanlines {
    /// The theme root's named coordinate space: the glass draws its rows in it
    /// and the wordmark reads its own position in it to line its rows up.
    public static let space = "TicToolsTheme.root"
    public static let pitch: Double = 3
    public static let firstRow: Double = 1
    public static let thickness: Double = 1
    /// The glass's own dimming, over the whole surface.
    public static let glassOpacity: Double = 0.2
    /// The wordmark's extra dimming on its letter faces, on top of the glass.
    public static let wordmarkOpacity: Double = 0.3

    /// The top of every raster row that crosses a view spanning
    /// `originY ..< originY + height` in the root's coordinates, returned in the
    /// view's own coordinates (0 = its top edge).
    public static func rows(originY: Double, height: Double) -> [Double] {
        guard height > 0 else { return [] }
        // First row whose bottom edge lies below the view's top.
        var k = ((originY - thickness - firstRow) / pitch).rounded(.down) + 1
        var result: [Double] = []
        while true {
            let y = firstRow + k * pitch
            if y >= originY + height { break }
            result.append(y - originY)
            k += 1
        }
        return result
    }
}

/// Frame timing for the CRT refresh sweep (Visualizer s125; Blob World's
/// `crt-sweep` rhythm: 9s travel, 2.6s rest).
///
/// A `TimelineSchedule` must yield STRICTLY increasing dates: SwiftUI walks the
/// sequence until it passes "now". Visualizer's first cut stepped from the
/// previous date with floating-point remainder arithmetic and at the
/// rest→travel boundary returned the same date forever (100% CPU). Every entry
/// is therefore computed from whole frame indices within a whole cycle, and is
/// clamped to move forward by at least one frame.
public enum RetroSweepTiming {
    public static let travel: TimeInterval = 9
    public static let rest: TimeInterval = 2.6
    public static var period: TimeInterval { travel + rest }
    public static let framesPerSecond: Double = 20

    /// The first schedule entry strictly after `date`.
    public static func nextEntry(after date: Date, lowFrequency: Bool = false) -> Date {
        let t = date.timeIntervalSinceReferenceDate
        let minimumStep = 1 / framesPerSecond
        if lowFrequency {
            return Date(timeIntervalSinceReferenceDate: (t + 1).rounded(.down))
        }
        let cycle = (t / period).rounded(.down)
        let cycleStart = cycle * period
        let phase = t - cycleStart
        let candidate: TimeInterval
        if phase < travel {
            let frame = (phase * framesPerSecond).rounded(.down) + 1
            let next = frame / framesPerSecond
            candidate = next < travel ? cycleStart + next : cycleStart + period
        } else {
            candidate = cycleStart + period
        }
        // Never the same instant (or earlier) again, whatever the rounding did.
        return Date(timeIntervalSinceReferenceDate: max(candidate, t + minimumStep))
    }

    /// 0...1 while the band travels; nil while it rests off-screen.
    public static func progress(at date: Date) -> Double? {
        let t = date.timeIntervalSinceReferenceDate
        let phase = t - (t / period).rounded(.down) * period
        guard phase >= 0, phase < travel else { return nil }
        return phase / travel
    }
}

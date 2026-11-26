import Foundation

/// The app's read-aloud speed (Settings → Text to Speech → Speed).
enum TTSSpeed {
    static let minimum = 0.5
    static let maximum = 2.0
    static let step = 0.05
    static let normal = 1.0
    static var range: ClosedRange<Double> { minimum...maximum }

    /// Clamped to the range; anything that is not a finite number is normal speed.
    static func clamped(_ speed: Double) -> Double {
        speed.isFinite ? min(maximum, max(minimum, speed)) : normal
    }

    /// Nearest slider position (multiples of 0.05, i.e. twentieths).
    static func snapped(_ speed: Double) -> Double {
        (clamped(speed) * 20).rounded() / 20
    }

    static func isNormal(_ speed: Double) -> Bool { abs(clamped(speed) - normal) < 0.0001 }

    /// The value handed to the synthesis scripts: "1.25" (always a dot).
    static func argument(_ speed: Double) -> String {
        String(format: "%.2f", clamped(speed))
    }

    /// The slider's label: "1.0×", "1.25×", "0.5×" (locale decimal mark).
    static func label(_ speed: Double, locale: Locale = .current) -> String {
        snapped(speed).formatted(.number.precision(.fractionLength(1...2)).locale(locale)) + "×"
    }
}

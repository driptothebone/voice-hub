import SwiftUI

/// Semantic status. The same meaning in both themes and every app, and never
/// the accent: a red app's error is still the status red, a green app's
/// "Running" still the status green.
///
/// Standard uses the system colours and SF Symbol shapes (a plain Mac look).
/// Retro uses phosphor tones picked to stay clearly apart from all four
/// accents (CIEDE2000 ≥ 12 from each, ≥ 25 from each other; system red sits
/// 6 from Voice Hub's red, system green 12.5 from Snippet Bar's) AND a
/// pixel glyph per tone (disc / cross / triangle / ring), so a status never
/// depends on hue alone.
public enum StatusTone: CaseIterable, Sendable {
    /// Running / OK.
    case good
    /// Error / recording.
    case problem
    /// Warning / pending.
    case warning
    /// Off / idle.
    case off

    /// The Standard (system) colour.
    public var color: Color {
        switch self {
        case .good: return .green
        case .problem: return .red
        case .warning: return .orange
        case .off: return .gray
        }
    }

    /// The Retro phosphor tone.
    public var retroShade: RetroTitlePixels.Shade {
        switch self {
        case .good: return RetroTitlePixels.Shade(hex: 0x34E2A0)    // mint phosphor
        case .problem: return RetroTitlePixels.Shade(hex: 0xFF5470) // rose red
        case .warning: return RetroTitlePixels.Shade(hex: 0xFFA040) // amber
        case .off: return RetroTitlePixels.Shade(hex: 0x8E8AA3)     // cool grey
        }
    }

    /// The colour for `theme`.
    public func color(in theme: VisualTheme) -> Color { theme.isRetro ? retroShade.color : color }

    /// Standard shape (SF Symbol, in-app only).
    public var symbolName: String {
        switch self {
        case .good: return "circle.fill"
        case .problem: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .off: return "circle"
        }
    }

    /// Retro shape, 7×7 pixels ("#" lit).
    public var glyph: [String] {
        switch self {
        case .good: return ["..###..", ".#####.", "#######", "#######", "#######", ".#####.", "..###.."]
        case .problem: return ["##...##", "###.###", ".#####.", "..###..", ".#####.", "###.###", "##...##"]
        case .warning: return ["...#...", "..###..", "..###..", ".#####.", ".#####.", "#######", "#######"]
        case .off: return ["..###..", ".#...#.", "#.....#", "#.....#", "#.....#", ".#...#.", "..###.."]
        }
    }
}

/// A status mark: Retro pixel glyph in the phosphor tone, Standard SF Symbol
/// in the system colour. Pair it with a word; VoiceOver reads `label` if set.
public struct StatusIndicator: View {
    @Environment(\.visualTheme) private var theme
    private let tone: StatusTone
    private let size: CGFloat

    /// `size`: the glyph's side in points (Retro draws whole-point pixels at
    /// 7 or 14; other sizes are rounded down to one of those).
    public init(_ tone: StatusTone, size: CGFloat = 7) {
        self.tone = tone
        self.size = size
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack {
            // Both marks stay in the tree; only one is visible (no identity swap).
            Image(systemName: tone.symbolName)
                .font(.system(size: size + 1, weight: .semibold))
                .foregroundStyle(tone.color)
                .opacity(retro ? 0 : 1)
            PixelGlyph(rows: tone.glyph, color: tone.retroShade.color, pixel: size >= 14 ? 2 : 1)
                .shadow(color: tone.retroShade.color.opacity(0.55), radius: 2)
                .opacity(retro ? 1 : 0)
        }
        .frame(width: max(size, 7), height: max(size, 7))
        .accessibilityHidden(true)
    }
}

/// A status chip: glyph + short word. Retro: a square chip in the tone (an
/// error chip is solid, so it can never pass for accent chrome). Standard: a
/// soft capsule in the system colour.
public struct StatusBadge: View {
    @Environment(\.visualTheme) private var theme
    private let tone: StatusTone
    private let text: String

    public init(_ tone: StatusTone, _ text: String) {
        self.tone = tone
        self.text = text
    }

    public var body: some View {
        let retro = theme.isRetro
        let tint = tone.color(in: theme)
        let solid = retro && tone == .problem
        HStack(spacing: 5) {
            ZStack {
                Image(systemName: tone.symbolName)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(tint)
                    .opacity(retro ? 0 : 1)
                PixelGlyph(rows: tone.glyph, color: solid ? RetroTitlePixels.floor.color : tint, pixel: 1)
                    .opacity(retro ? 1 : 0)
            }
            .frame(width: 8, height: 8)
            Text(retro ? text.uppercased() : text)
                .font(retro ? .system(size: 10, weight: .bold, design: .monospaced) : .caption.weight(.medium))
                .foregroundStyle(solid ? RetroTitlePixels.floor.color : tint)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, retro ? 6 : 7)
        .padding(.vertical, retro ? 3 : 2)
        .background {
            RoundedRectangle(cornerRadius: retro ? 0 : 20, style: .continuous)
                .fill(solid ? tint : tint.opacity(retro ? 0.10 : 0.15))
        }
        .overlay {
            RoundedRectangle(cornerRadius: retro ? 0 : 20, style: .continuous)
                .strokeBorder(retro ? tint.opacity(0.7) : Color.clear, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Pixels from text rows ("#" lit), whole points per pixel.
struct PixelGlyph: View {
    let rows: [String]
    let color: Color
    var pixel: CGFloat = 1

    var body: some View {
        let width = CGFloat(rows.first?.count ?? 0) * pixel
        Canvas { context, _ in
            var path = Path()
            for (y, row) in rows.enumerated() {
                for (x, ch) in row.enumerated() where ch == "#" {
                    path.addRect(CGRect(x: CGFloat(x) * pixel, y: CGFloat(y) * pixel, width: pixel, height: pixel))
                }
            }
            context.fill(path, with: .color(color))
        }
        .frame(width: width, height: CGFloat(rows.count) * pixel)
    }
}

// MARK: - Colour distance

/// CIEDE2000 colour difference between two sRGB shades (D65). ~2.3 is a
/// just-noticeable difference; the kit asks ≥ 12 between a status tone and
/// any accent.
public enum ColorDistance {
    public static func ciede2000(_ x: RetroTitlePixels.Shade, _ y: RetroTitlePixels.Shade) -> Double {
        ciede2000(lab: lab(x), lab(y))
    }

    /// The same between two unrounded CIELAB values (`lab(r:g:b:)`).
    static func ciede2000(lab x: (Double, Double, Double), _ y: (Double, Double, Double)) -> Double {
        let (l1, a1, b1) = x, (l2, a2, b2) = y
        func rad(_ d: Double) -> Double { d * .pi / 180 }
        func deg(_ r: Double) -> Double { r * 180 / .pi }
        let c1 = (a1 * a1 + b1 * b1).squareRoot(), c2 = (a2 * a2 + b2 * b2).squareRoot()
        let cb = (c1 + c2) / 2
        let g = 0.5 * (1 - (pow(cb, 7) / (pow(cb, 7) + pow(25, 7))).squareRoot())
        let a1p = a1 * (1 + g), a2p = a2 * (1 + g)
        let c1p = (a1p * a1p + b1 * b1).squareRoot(), c2p = (a2p * a2p + b2 * b2).squareRoot()
        func hue(_ b: Double, _ a: Double) -> Double {
            let h = deg(atan2(b, a))
            return h < 0 ? h + 360 : h
        }
        let h1p = hue(b1, a1p), h2p = hue(b2, a2p)
        let dL = l2 - l1, dC = c2p - c1p
        var dh = h2p - h1p
        if c1p * c2p == 0 { dh = 0 } else if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        let dH = 2 * (c1p * c2p).squareRoot() * sin(rad(dh / 2))
        let lb = (l1 + l2) / 2, cbp = (c1p + c2p) / 2
        var hb: Double
        if c1p * c2p == 0 { hb = h1p + h2p } else if abs(h1p - h2p) <= 180 { hb = (h1p + h2p) / 2 }
        else if h1p + h2p < 360 { hb = (h1p + h2p + 360) / 2 } else { hb = (h1p + h2p - 360) / 2 }
        let t = 1 - 0.17 * cos(rad(hb - 30)) + 0.24 * cos(rad(2 * hb)) + 0.32 * cos(rad(3 * hb + 6))
            - 0.20 * cos(rad(4 * hb - 63))
        let dTheta = 30 * exp(-pow((hb - 275) / 25, 2))
        let rc = 2 * (pow(cbp, 7) / (pow(cbp, 7) + pow(25, 7))).squareRoot()
        let sl = 1 + 0.015 * pow(lb - 50, 2) / (20 + pow(lb - 50, 2)).squareRoot()
        let sc = 1 + 0.045 * cbp, sh = 1 + 0.015 * cbp * t
        let rt = -sin(rad(2 * dTheta)) * rc
        return (pow(dL / sl, 2) + pow(dC / sc, 2) + pow(dH / sh, 2) + rt * (dC / sc) * (dH / sh)).squareRoot()
    }

    static func lab(_ s: RetroTitlePixels.Shade) -> (Double, Double, Double) {
        lab(r: Double(s.r), g: Double(s.g), b: Double(s.b))
    }

    /// CIELAB (D65) of an sRGB colour given as unrounded 0…255 channels.
    static func lab(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        func lin(_ c: Double) -> Double {
            let v = c / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let r = lin(r), g = lin(g), b = lin(b)
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 0.008856 ? pow(t, 1.0 / 3) : 7.787 * t + 16.0 / 116 }
        return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
    }
}

import CoreGraphics
import CoreText
import Foundation

// SHARED suite file (owner, 2026-10-02). This kit copy is now the source
// of truth. It started as the app copies —
//   Visualizer  Sources/ClaudeVisualizerCore/RetroTitlePixels.swift
//   Voice Hub   VoiceHub/Sources/VoiceCore/RetroTitlePixels.swift
// Differences: `Block` and `Shade` are `Sendable` (Swift 6 mode) and `Shade`
// is `Hashable`; and since kit 1.2 (owner, 2026-10-04) the fade steps are one
// POINT wide at every screen scale (the chunky 1x look, also on Retina),
// where the app copies use one device pixel. Apps drop their copy when they
// adopt the kit.

/// How every suite Retro title is drawn: ONE method for all apps.
///
/// - Letters are whole-point blocks taken from Press Start 2P's own 8×8
///   bitmaps, never `Text`: macOS antialiases text edges by about half a
///   pixel, which left a soft fringe around every letter that the coloured
///   edges showed through.
/// - A teal edge (left) and the app's colour (right) each fade out over three
///   opaque shades, one point per step, under an opaque face.
/// - The title is drawn on the 1x pixel grid at every screen scale (owner,
///   2026-10-04: the 1x wordmark's chunky look; the finer 2x fade read as
///   "too defined"). On Retina each 1x pixel becomes a 2×2 block of device
///   pixels: the same blocks and the same fade, scaled up whole, no smoothing. The
///   outermost step is drawn first, so brighter steps and the face cover it;
///   in a letter gap the gap reads accent-1, accent-2, teal-2, teal-1.
public enum RetroTitlePixels {
    /// A filled rectangle of the letter face, in points from the text's top-left.
    public struct Block: Equatable, Sendable {
        public let x, y, w, h: CGFloat

        public init(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
            self.x = x; self.y = y; self.w = w; self.h = h
        }
    }

    /// An opaque sRGB colour, 0–255 per channel.
    public struct Shade: Hashable, Sendable {
        public let r, g, b: Int

        public init(hex: Int) {
            r = (hex >> 16) & 0xFF; g = (hex >> 8) & 0xFF; b = hex & 0xFF
        }

        public init(r: Int, g: Int, b: Int) {
            self.r = r; self.g = g; self.b = b
        }

        /// "#RRGGBB".
        public var hex: String { String(format: "#%02X%02X%02X", r, g, b) }

        /// `floor + (self − floor) × keep` per channel, rounded: an opaque mix,
        /// so neighbouring steps never blend into each other.
        public func keeping(_ keep: Double, toward floor: Shade) -> Shade {
            func mix(_ c: Int, _ f: Int) -> Int { Int((Double(f) + Double(c - f) * keep).rounded()) }
            return Shade(r: mix(r, floor.r), g: mix(g, floor.g), b: mix(b, floor.b))
        }
    }

    /// The Retro floor, #06050B — what every fade step falls toward.
    public static let floor = Shade(hex: 0x06050B)
    /// The left edge in every suite app, #26E8FF.
    public static let teal = Shade(hex: 0x26E8FF)
    /// How much of the edge colour each step keeps, inner (next to the face)
    /// to outer. Owner-approved 2026-10-02: between the single solid edge
    /// (about 55–60 %) and round 2's "too intense" 100/70/40.
    public static let fadeKeep: [Double] = [0.80, 0.50, 0.22]

    /// The three opaque shades of `base`, inner to outer.
    public static func fade(_ base: Shade) -> [Shade] {
        fadeKeep.map { base.keeping($0, toward: floor) }
    }

    /// How far step `index` (0 = inner) sits from the face: `index + 1`
    /// points, i.e. 1x pixels, at every display scale.
    public static func stepOffset(_ index: Int) -> CGFloat {
        CGFloat(index + 1)
    }

    /// How far the outer step reaches past the face on each side (3pt). The
    /// drawing is that much wider on both sides and pads it back, so layout
    /// keeps the face's width and the outer step is never clipped.
    public static var fadeReach: CGFloat { stepOffset(fadeKeep.count - 1) }

    /// The font's own hyphen is one font pixel thin and sits half a pixel right
    /// of centre, so it read as a stray line. This one has the letters' stem
    /// weight (2 font pixels), is 5 font pixels wide, and is centred on the
    /// glyph box and on the capitals' middle — the same centre as E's bar.
    public static func hyphen(fontPixel: CGFloat) -> Block {
        Block(x: fontPixel, y: fontPixel * 7 / 2 - fontPixel, w: fontPixel * 5, h: fontPixel * 2)
    }

    /// The face blocks for `text`: lit font pixels become `fontPixel`-sized
    /// blocks (runs merged per row), each character one 8-font-pixel cell
    /// (the face is monospaced); "-" becomes `hyphen`. `font` must be the face
    /// at 8pt (1px per font pixel).
    public static func blocks(for text: String, font: CTFont, fontPixel: CGFloat) -> [Block] {
        var blocks: [Block] = []
        for (index, character) in text.enumerated() {
            let x0 = CGFloat(index) * fontPixel * 8
            if character == "-" {
                let h = hyphen(fontPixel: fontPixel)
                blocks.append(Block(x: x0 + h.x, y: h.y, w: h.w, h: h.h))
                continue
            }
            for (row, bits) in glyphBitmap(character, font: font).enumerated() {
                var column = 0
                while column < bits.count {
                    guard bits[column] else { column += 1; continue }
                    let start = column
                    while column < bits.count && bits[column] { column += 1 }
                    blocks.append(Block(x: x0 + CGFloat(start) * fontPixel, y: CGFloat(row) * fontPixel,
                                        w: CGFloat(column - start) * fontPixel, h: fontPixel))
                }
            }
        }
        return blocks
    }

    /// One character's 8×8 bitmap, top row first, rasterized without
    /// antialiasing or smoothing (the face's baseline is the cell bottom).
    public static func glyphBitmap(_ character: Character, font: CTFont) -> [[Bool]] {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side)
        let utf16 = Array(String(character).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        guard CTFontGetGlyphsForCharacters(font, utf16, &glyphs, utf16.count) else {
            return Array(repeating: Array(repeating: false, count: side), count: side)
        }
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setAllowsAntialiasing(false)
            context.setShouldAntialias(false)
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
            context.setFillColor(gray: 1, alpha: 1)
            CTFontDrawGlyphs(font, [glyphs[0]], [CGPoint(x: 0, y: 0)], 1, context)
        }
        return (0..<side).map { row in (0..<side).map { pixels[row * side + $0] > 127 } }
    }
}

import Accelerate
import CoreGraphics
import SwiftUI

/// The colours of one app's CRT-TV icon: the housing, the glass and the
/// sprite's glow and colour split. The identity board's `TH.vis` / `TH.vox`
/// themes for Visualizer and Voice Hub; derived from the accent for new apps.
public struct TicToolsIconTheme: Hashable, Sendable {
    /// Colour split copy left of the sprite (every app: board cyan #2EE6FF).
    public let splitLeft: RetroTitlePixels.Shade
    /// Colour split copy right of the sprite.
    public let splitRight: RetroTitlePixels.Shade
    /// The phosphor bloom behind the sprite.
    public let glow: RetroTitlePixels.Shade
    /// Housing gradient, top and bottom.
    public let bezelTop: RetroTitlePixels.Shade
    public let bezelBottom: RetroTitlePixels.Shade
    /// The glass's centre colour (it falls to near-black at the edge).
    public let screen: RetroTitlePixels.Shade
    /// The glass's 24-unit grid, drawn at 9 %.
    public let grid: RetroTitlePixels.Shade

    public init(splitLeft: RetroTitlePixels.Shade = TicToolsIconTheme.boardCyan, splitRight: RetroTitlePixels.Shade,
                glow: RetroTitlePixels.Shade, bezelTop: RetroTitlePixels.Shade, bezelBottom: RetroTitlePixels.Shade,
                screen: RetroTitlePixels.Shade, grid: RetroTitlePixels.Shade) {
        self.splitLeft = splitLeft
        self.splitRight = splitRight
        self.glow = glow
        self.bezelTop = bezelTop
        self.bezelBottom = bezelBottom
        self.screen = screen
        self.grid = grid
    }

    public static let boardCyan = RetroTitlePixels.Shade(hex: 0x2EE6FF)

    /// Board `TH.vis`.
    public static let visualizer = TicToolsIconTheme(
        splitRight: .init(hex: 0xFF2BD6), glow: .init(hex: 0xA855FF), bezelTop: .init(hex: 0x2A1C3F),
        bezelBottom: .init(hex: 0x0B0713), screen: .init(hex: 0x1D0B36), grid: .init(hex: 0xA855FF))
    /// Board `TH.vox`.
    public static let voiceHub = TicToolsIconTheme(
        splitRight: .init(hex: 0xFF2E4D), glow: .init(hex: 0xFF2E4D), bezelTop: .init(hex: 0x3A1820),
        bezelBottom: .init(hex: 0x100508), screen: .init(hex: 0x2C0710), grid: .init(hex: 0xFF2E4D))

    /// A new app's theme, made the way the board's two themes relate to their
    /// hue: the board's saturations (housing 40 % → 50 %, glass 70 %) at the
    /// brightness (Rec. 709 luma) the purple and red themes share — housing
    /// 0.128 → 0.032, glass 0.066 — so a green or yellow TV is as dark as the
    /// purple one, not lighter. Glow and grid = `glow`, right split = the accent.
    public static func derived(accent: RetroTitlePixels.Shade, glow: RetroTitlePixels.Shade) -> TicToolsIconTheme {
        let hue = glow.hsl.h
        return TicToolsIconTheme(splitRight: accent, glow: glow,
                                 bezelTop: .init(h: hue, s: 0.40, luma: 0.128),
                                 bezelBottom: .init(h: hue, s: 0.50, luma: 0.032),
                                 screen: .init(h: hue, s: 0.70, luma: 0.066), grid: glow)
    }
}

extension RetroTitlePixels.Shade {
    /// Hue (degrees), saturation and lightness (0…1).
    var hsl: (h: Double, s: Double, l: Double) {
        let r = Double(r) / 255, g = Double(g) / 255, b = Double(b) / 255
        let mx = max(r, g, b), mn = min(r, g, b), l = (mx + mn) / 2
        guard mx > mn else { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: Double
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60
        return (h, s, l)
    }

    init(h: Double, s: Double, l: Double) {
        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        let (r, g, b): (Double, Double, Double)
        switch h {
        case ..<60: (r, g, b) = (c, x, 0)
        case ..<120: (r, g, b) = (x, c, 0)
        case ..<180: (r, g, b) = (0, c, x)
        case ..<240: (r, g, b) = (0, x, c)
        case ..<300: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        self.init(r: Int(((r + m) * 255).rounded()), g: Int(((g + m) * 255).rounded()), b: Int(((b + m) * 255).rounded()))
    }

    /// The HSL colour of hue `h` and saturation `s` whose Rec. 709 luma (on the
    /// sRGB values) is `luma`.
    init(h: Double, s: Double, luma: Double) {
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if TicToolsBrand.luma(RetroTitlePixels.Shade(h: h, s: s, l: mid)) < luma { low = mid } else { high = mid }
        }
        self.init(h: h, s: s, l: (low + high) / 2)
    }

    func cg(_ alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(alpha))
    }
}

/// The one suite app icon: an Apple-style CRT TV whose glass shows the
/// app's pixel logo glowing in its accent, with the colour split, scanlines,
/// vignette and gloss. Same housing for every app; only the theme colours and
/// the sprite change.
///
/// From 128px up it is the identity board's own `icon()` drawing (the
/// shipping Visualizer and Voice Hub icons), ported to Core Graphics: a
/// 512-unit design scaled into the macOS icon grid (an 824px body centred in
/// 1024, 100px margin). Blur uses the browser's three-box Gaussian, so the
/// bloom matches the board. At 64px and below the board's fine detail turns
/// to mush, so a pixel-snapped redraw of the same TV takes over: whole-pixel
/// sprite cells (the full sprite at 64px with a light bloom and the colour
/// split). At 32 and 16px the simplified variant (owner, 2026-10-04): the
/// logo's `small` (32px) or `micro` (16px) sprite, flat and bright — no
/// bloom, no colour split, no gloss, a lighter edge falloff (none at 16px)
/// and outlines lifted toward the body colour, so the silhouette carries.
public enum TicToolsIcon {
    /// The standard macOS iconset files: (file name, pixel size).
    public static let iconsetFiles: [(name: String, pixels: Int)] = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32), ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256), ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512), ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
    ]

    /// The icon for `brand` at `pixels` × `pixels` (transparent outside the body).
    public static func image(for brand: TicToolsBrand, pixels: Int) -> CGImage? {
        image(theme: brand.iconTheme, logo: brand.logo, pixels: pixels)
    }

    public static func image(theme: TicToolsIconTheme, logo: TicToolsLogo, pixels: Int) -> CGImage? {
        if pixels <= 64 { return small(theme: theme, logo: logo, pixels: pixels) }
        if pixels == 1024 { return board(theme: theme, logo: logo, pixels: 1024) }
        // Larger sizes: downsample the 1024 master (how the shipping iconsets
        // were made), so every size has the same bloom.
        guard let master = board(theme: theme, logo: logo, pixels: 1024),
              let ctx = context(pixels) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(master, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return ctx.makeImage()
    }

    // MARK: - Board drawing (128px and up)

    /// The board's `icon(rows, pal, t, true)`, in its own 512-unit coordinates.
    static func board(theme t: TicToolsIconTheme, logo: TicToolsLogo, pixels n: Int) -> CGImage? {
        let N = CGFloat(n)
        let k = N * 824 / 1024 / 512
        let margin = N * 100 / 1024
        // y-down 512-unit space inside the macOS icon grid, like the canvas.
        let ctm = CGAffineTransform(translationX: 0, y: N).scaledBy(x: 1, y: -1)
            .translatedBy(x: margin, y: margin).scaledBy(x: k, y: k)
        guard let c = context(n) else { return nil }
        c.concatenate(ctm)
        let S: CGFloat = 512
        func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
            CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
        }
        func linear(_ colors: [CGColor], _ stops: [CGFloat], from: CGPoint, to: CGPoint) {
            guard let g = CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: stops) else { return }
            c.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        let white = { (a: Double) in CGColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(a)) }
        let black = { (a: Double) in CGColor(srgbRed: 0, green: 0, blue: 0, alpha: CGFloat(a)) }

        // Housing.
        c.saveGState()
        c.addPath(rr(0, 0, S, S, 114)); c.clip()
        linear([t.bezelTop.cg(), t.bezelBottom.cg()], [0, 1], from: .zero, to: CGPoint(x: 0, y: S))
        linear([white(0.14), white(0)], [0, 0.5], from: .zero, to: CGPoint(x: 0, y: S))
        c.restoreGState()
        c.addPath(rr(1.5, 1.5, S - 3, S - 3, 113)); c.setStrokeColor(white(0.1)); c.setLineWidth(3); c.strokePath()

        // Glass.
        let sx: CGFloat = 60, sy: CGFloat = 56, sw: CGFloat = 392, sh: CGFloat = 372
        c.addPath(rr(sx - 6, sy - 6, sw + 12, sh + 12, 76)); c.setFillColor(black(1)); c.fillPath()
        c.saveGState()
        c.addPath(rr(sx, sy, sw, sh, 70)); c.clip()
        if let g = CGGradient(colorsSpace: srgb, colors: [t.screen.cg(), RetroTitlePixels.Shade(hex: 0x020104).cg()] as CFArray,
                              locations: [0, 1]) {
            c.drawRadialGradient(g, startCenter: CGPoint(x: S / 2, y: sy + sh * 0.45), startRadius: 10,
                                 endCenter: CGPoint(x: S / 2, y: sy + sh / 2), endRadius: sw * 0.75,
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        c.setFillColor(t.grid.cg(0.09))
        var x = sx
        while x < sx + sw { c.fill(CGRect(x: x, y: sy, width: 1, height: sh)); x += 24 }
        var y = sy
        while y < sy + sh { c.fill(CGRect(x: sx, y: y, width: sw, height: 1)); y += 24 }

        // The sprite as LED cells on its own layer, then bloom, soft copy,
        // colour split and the sharp sprite on top.
        let cell: CGFloat = 18, ox = S / 2 - 8 * cell, oy = sy + sh / 2 - 8 * cell
        guard let layer = drawLayer(n, ctm: ctm, draw: { lx in
            for p in logo.cells() {
                led(lx, ox + CGFloat(p.x) * cell, oy + CGFloat(p.y) * cell, cell, cell, p.shade.cg())
            }
        }) else { return nil }
        c.saveGState()
        c.concatenate(ctm.inverted()) // device pixels for the layer images
        let full = CGRect(x: 0, y: 0, width: N, height: N)
        if let bloom = tint(layer, t.glow.cg(), n).flatMap({ blur($0, sigma: 26 * k) }) {
            c.setAlpha(0.85); c.draw(bloom, in: full)
        }
        if let soft = blur(layer, sigma: 6 * k) { c.setAlpha(0.5); c.draw(soft, in: full) }
        c.setAlpha(0.9)
        if let a = tint(layer, t.splitLeft.cg(), n) { c.draw(a, in: full.offsetBy(dx: -6 * k, dy: 0)) }
        if let b = tint(layer, t.splitRight.cg(), n) { c.draw(b, in: full.offsetBy(dx: 6 * k, dy: 0)) }
        c.setAlpha(1); c.draw(layer, in: full)
        c.restoreGState()

        // Scanlines, vignette, gloss.
        c.setFillColor(black(0.34))
        y = sy
        while y < sy + sh { c.fill(CGRect(x: sx, y: y, width: sw, height: 2)); y += 5 }
        if let g = CGGradient(colorsSpace: srgb, colors: [black(0), black(0.75)] as CFArray, locations: [0, 1]) {
            let center = CGPoint(x: S / 2, y: sy + sh / 2)
            c.drawRadialGradient(g, startCenter: center, startRadius: sw * 0.3, endCenter: center, endRadius: sw * 0.72,
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        c.saveGState()
        let ellipse = CGMutablePath()
        let rx = sw * 0.42, ry = sh * 0.2
        ellipse.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry),
                           transform: CGAffineTransform(translationX: sx + sw * 0.3, y: sy + sh * 0.18).rotated(by: -0.35))
        c.addPath(ellipse); c.clip()
        linear([white(0.16), white(0.03), white(0)], [0, 0.45, 0.46],
               from: CGPoint(x: sx, y: sy), to: CGPoint(x: sx + sw * 0.6, y: sy + sh * 0.6))
        c.restoreGState()
        c.restoreGState() // glass clip

        c.addPath(rr(sx, sy, sw, sh, 70)); c.setStrokeColor(black(0.9)); c.setLineWidth(4); c.strokePath()
        c.addPath(rr(sx - 7, sy - 7, sw + 14, sh + 14, 77)); c.setStrokeColor(white(0.07)); c.setLineWidth(2); c.strokePath()

        // Power LED and the four vent dots.
        c.saveGState()
        let ledGreen = RetroTitlePixels.Shade(hex: 0x22E37A).cg()
        c.setShadow(offset: .zero, blur: 16 * k, color: ledGreen)
        c.setFillColor(ledGreen); c.fill(CGRect(x: 398, y: 452, width: 22, height: 12))
        c.restoreGState()
        c.setFillColor(white(0.12))
        for i in 0..<4 { c.fill(CGRect(x: 92 + CGFloat(i) * 16, y: 454, width: 8, height: 8)) }
        return c.makeImage()
    }

    /// The board's `led()`: one sprite cell with a 3×2 sub-pixel lattice and a
    /// top highlight.
    private static func led(_ c: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ col: CGColor) {
        c.setFillColor(col); c.fill(CGRect(x: x, y: y, width: w, height: h))
        c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        let g = max(1, (w * 0.07).rounded())
        for i in 1..<3 {
            c.fill(CGRect(x: (x + w * CGFloat(i) / 3 - g / 2).rounded(), y: y, width: g, height: h))
        }
        c.fill(CGRect(x: x, y: (y + h / 2 - g / 2).rounded(), width: w, height: g))
        c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18)); c.fill(CGRect(x: x, y: y, width: w, height: max(1, g)))
    }

    // MARK: - Pixel-snapped redraw (64px and below)

    /// The same TV at 16, 32 and 64px: whole-pixel housing, glass and sprite
    /// cells so it stays sharp; a light bloom and the colour split only where a
    /// pixel is small enough to carry them (64px). 32 and 16px are the
    /// simplified variant (see the type's note).
    static func small(theme t: TicToolsIconTheme, logo: TicToolsLogo, pixels n: Int) -> CGImage? {
        guard let c = context(n) else { return nil }
        let N = CGFloat(n)
        c.translateBy(x: 0, y: N); c.scaleBy(x: 1, y: -1)
        let micro = n < 32
        let simple = n <= 32
        // u = device pixels per 32px-design pixel.
        let u = N / 32
        func px(_ v: CGFloat) -> CGFloat { (v * u).rounded() }
        func rr(_ r: CGRect, _ radius: CGFloat) -> CGPath {
            CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let body = micro ? CGRect(x: 1, y: 1, width: 14, height: 14)
            : CGRect(x: px(2), y: px(2), width: N - 2 * px(2), height: N - 2 * px(2))
        let glass = micro ? CGRect(x: 2, y: 2, width: 12, height: 10)
            : CGRect(x: px(4), y: px(4), width: N - 2 * px(4), height: px(20))
        let white = { (a: Double) in CGColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(a)) }

        // Housing with its top sheen and hairline.
        c.saveGState()
        c.addPath(rr(body, body.width * 0.22)); c.clip()
        if let g = CGGradient(colorsSpace: srgb, colors: [t.bezelTop.cg(), t.bezelBottom.cg()] as CFArray, locations: [0, 1]) {
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY), options: [])
        }
        if let g = CGGradient(colorsSpace: srgb, colors: [white(0.16), white(0)] as CFArray, locations: [0, 0.5]) {
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY),
                                 options: [.drawsAfterEndLocation])
        }
        c.restoreGState()
        if !micro {
            c.addPath(rr(body.insetBy(dx: 0.5 * u, dy: 0.5 * u), body.width * 0.22 - 0.5 * u))
            c.setStrokeColor(white(0.12)); c.setLineWidth(u); c.strokePath()
        }

        // Black bezel ring, then the glass.
        let ring = micro ? 0.0 : max(1, px(1))
        c.addPath(rr(glass.insetBy(dx: -ring, dy: -ring), glass.width * 0.2 + ring))
        c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)); c.fillPath()
        c.saveGState()
        c.addPath(rr(glass, glass.width * 0.2)); c.clip()
        if let g = CGGradient(colorsSpace: srgb, colors: [t.screen.cg(), RetroTitlePixels.Shade(hex: 0x020104).cg()] as CFArray,
                              locations: [0, 1]) {
            let center = CGPoint(x: glass.midX, y: glass.midY)
            c.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: glass.width * 0.75,
                                 options: [.drawsAfterEndLocation])
        }

        // Sprite: whole pixels per cell, centred in the glass.
        let side = logo.side(micro: micro)
        let cell: CGFloat = micro ? 1 : max(1, (u).rounded())
        let spriteSide = CGFloat(side) * cell
        let origin = CGPoint(x: (glass.midX - spriteSide / 2).rounded(), y: (glass.midY - spriteSide / 2).rounded())
        let cells = logo.cells(micro: micro, small: simple && !micro)
        // Small sizes: the dark outline shade halfway to the body, so the
        // logo's edge stands off the dark glass.
        let bodyShade = logo.palette["B"]
        func shade(_ p: (x: Int, y: Int, key: Character, shade: RetroTitlePixels.Shade)) -> CGColor {
            guard simple, p.key == "D", let bodyShade else { return p.shade.cg() }
            return p.shade.keeping(0.55, toward: bodyShade).cg()
        }
        func drawSprite(_ ctx: CGContext, dx: CGFloat = 0, color: CGColor? = nil) {
            for p in cells {
                ctx.setFillColor(color ?? shade(p))
                ctx.fill(CGRect(x: origin.x + CGFloat(p.x) * cell + dx, y: origin.y + CGFloat(p.y) * cell,
                                width: cell, height: cell))
            }
        }
        if n >= 64 {
            let ctm = CGAffineTransform(translationX: 0, y: N).scaledBy(x: 1, y: -1)
            if let layer = drawLayer(n, ctm: ctm, draw: { drawSprite($0) }) {
                c.saveGState()
                c.concatenate(ctm.inverted())
                let full = CGRect(x: 0, y: 0, width: N, height: N)
                if let bloom = tint(layer, t.glow.cg(), n).flatMap({ blur($0, sigma: 3 * u) }) {
                    c.setAlpha(0.8); c.draw(bloom, in: full)
                }
                c.setAlpha(0.9)
                if let a = tint(layer, t.splitLeft.cg(), n) { c.draw(a, in: full.offsetBy(dx: -1, dy: 0)) }
                if let b = tint(layer, t.splitRight.cg(), n) { c.draw(b, in: full.offsetBy(dx: 1, dy: 0)) }
                c.restoreGState()
            }
        }
        drawSprite(c)
        if n >= 64 {
            // Scanlines every 4px, as on the big icon (every 5 of 512 units).
            c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22))
            var y = glass.minY + 1
            while y < glass.maxY { c.fill(CGRect(x: glass.minX, y: y, width: glass.width, height: 1)); y += 3 }
        }
        // Edge falloff (lighter at 32px, none at 16px) and, at 64px, a gloss sliver.
        let falloff: CGFloat = micro ? 0 : simple ? 0.3 : 0.55
        if falloff > 0, let g = CGGradient(colorsSpace: srgb, colors: [CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0),
                                                                       CGColor(srgbRed: 0, green: 0, blue: 0, alpha: falloff)] as CFArray,
                                           locations: [0, 1]) {
            let center = CGPoint(x: glass.midX, y: glass.midY)
            c.drawRadialGradient(g, startCenter: center, startRadius: glass.width * 0.38, endCenter: center,
                                 endRadius: glass.width * 0.78, options: [.drawsAfterEndLocation])
        }
        if !simple {
            c.setFillColor(white(0.10))
            c.fill(CGRect(x: glass.minX + px(1), y: glass.minY + px(1), width: px(7), height: max(1, px(1))))
        }
        c.restoreGState()

        // Power LED (and vent dots once there is room).
        let ledRect = micro ? CGRect(x: 11, y: 13, width: 2, height: 1)
            : CGRect(x: N - px(9), y: N - px(6), width: px(3), height: max(1, px(1.5)))
        c.saveGState()
        let ledGreen = RetroTitlePixels.Shade(hex: 0x22E37A).cg()
        if n >= 64 { c.setShadow(offset: .zero, blur: 2 * u, color: ledGreen) }
        c.setFillColor(ledGreen); c.fill(ledRect)
        c.restoreGState()
        if n >= 32 {
            c.setFillColor(white(0.14))
            for i in 0..<4 {
                c.fill(CGRect(x: px(6) + CGFloat(i) * px(2), y: N - px(6), width: max(1, px(1)), height: max(1, px(1))))
            }
        }
        return c.makeImage()
    }

    // MARK: - Helpers

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func context(_ n: Int) -> CGContext? {
        let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: srgb,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        c?.setShouldAntialias(true)
        return c
    }

    /// A transparent layer drawn in `ctm` space.
    private static func drawLayer(_ n: Int, ctm: CGAffineTransform, draw: (CGContext) -> Void) -> CGImage? {
        guard let c = context(n) else { return nil }
        c.concatenate(ctm)
        draw(c)
        return c.makeImage()
    }

    /// The canvas `tint()`: `image`'s alpha filled with `color`.
    private static func tint(_ image: CGImage, _ color: CGColor, _ n: Int) -> CGImage? {
        guard let c = context(n) else { return nil }
        let full = CGRect(x: 0, y: 0, width: n, height: n)
        c.draw(image, in: full)
        c.setBlendMode(.sourceIn)
        c.setFillColor(color); c.fill(full)
        return c.makeImage()
    }

    /// A Gaussian blur of standard deviation `sigma` px, made the way browsers
    /// make CSS `blur()` (Filter Effects spec): three box blurs of size
    /// d = ⌊sigma × 3√(2π)/4 + ½⌋ (rounded up to odd). Outside the image is
    /// transparent.
    static func blur(_ image: CGImage, sigma: CGFloat) -> CGImage? {
        guard sigma > 0.5 else { return image }
        var d = UInt32((sigma * 3 * (2 * CGFloat.pi).squareRoot() / 4 + 0.5).rounded(.down))
        if d % 2 == 0 { d += 1 }
        let w = image.width, h = image.height
        guard let c = context(w) , w == h else { return nil }
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = c.data else { return nil }
        let src = vImage_Buffer(data: data, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: c.bytesPerRow)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: c.bytesPerRow * h, alignment: 64)
        defer { scratch.deallocate() }
        let dst = vImage_Buffer(data: scratch, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: c.bytesPerRow)
        var clear: [UInt8] = [0, 0, 0, 0]
        for pass in 0..<3 {
            let (from, to) = pass % 2 == 0 ? (src, dst) : (dst, src)
            var f = from, t = to
            vImageBoxConvolve_ARGB8888(&f, &t, nil, 0, 0, d, d, &clear, vImage_Flags(kvImageBackgroundColorFill))
        }
        // Three passes end in `dst`; copy back into the context's buffer.
        memcpy(src.data, dst.data, c.bytesPerRow * h)
        return c.makeImage()
    }
}

public extension TicToolsBrand {
    /// The brand's icon colours: the board themes for Visualizer and Voice
    /// Hub, derived from the accent and logo for any other app.
    var iconTheme: TicToolsIconTheme {
        switch id {
        case TicToolsBrand.visualizer.id: return .visualizer
        case TicToolsBrand.voiceHub.id: return .voiceHub
        default: return .derived(accent: accent, glow: logo.palette["B"] ?? accent)
        }
    }
}

/// The brand's app icon as a view, drawn by `TicToolsIcon` at the view's
/// pixel size (so 16/32pt get the pixel-snapped redraw).
public struct TicToolsIconView: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.ticToolsBrand) private var environmentBrand
    private let brand: TicToolsBrand?
    private let size: CGFloat

    public init(brand: TicToolsBrand? = nil, size: CGFloat = 64) {
        self.brand = brand
        self.size = size
    }

    public var body: some View {
        let pixels = Int((size * displayScale).rounded())
        Group {
            if let image = TicToolsIconCache.image(brand ?? environmentBrand, pixels) {
                Image(decorative: image, scale: displayScale).interpolation(.high)
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

@MainActor
private enum TicToolsIconCache {
    struct Key: Hashable { let brand: TicToolsBrand; let pixels: Int }
    static var cache: [Key: CGImage] = [:]

    static func image(_ brand: TicToolsBrand, _ pixels: Int) -> CGImage? {
        let key = Key(brand: brand, pixels: pixels)
        if let hit = cache[key] { return hit }
        let made = TicToolsIcon.image(for: brand, pixels: pixels)
        cache[key] = made
        return made
    }
}

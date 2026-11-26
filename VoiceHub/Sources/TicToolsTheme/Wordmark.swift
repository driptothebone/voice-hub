import CoreText
import SwiftUI

/// The app's name. Retro: the approved CRT title — Press Start 2P drawn as
/// whole-point blocks from the face's own 8×8 bitmaps (no antialiased
/// fringe), a three-shade teal fade left and an accent fade right, one point
/// per step, under the brand's opaque face (white; Visualizer `#F6F3FF`)
/// whose own raster rows are darkened again — how Visualizer and Voice Hub
/// draw their titles at 1x. It is drawn on the 1x point grid at every scale,
/// so on Retina it is the 1x title scaled up 2×2 (owner, 2026-10-04).
/// Standard: the plain name in the system headline font.
///
/// One `Text` carries layout and accessibility in both themes (clear in
/// Retro, with the drawing as an overlay), so a theme switch changes values,
/// not the view tree. VoiceOver reads the plain name once, as a header.
public struct TicToolsWordmark: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var environmentBrand
    private let brand: TicToolsBrand?
    private let fontPixel: CGFloat

    /// - Parameters:
    ///   - brand: the app; nil uses the brand set by `themeRoot`.
    ///   - pixelSize: points per font pixel. Whole points keep the title crisp
    ///     at 1x; 2 (a 16pt title) is the approved header size.
    public init(brand: TicToolsBrand? = nil, pixelSize: Int = 2) {
        self.brand = brand
        self.fontPixel = CGFloat(max(pixelSize, 1))
    }

    public var body: some View {
        let brand = brand ?? environmentBrand
        let retro = theme.isRetro
        // `.fontDesign(nil)`: the Retro root sets `.monospaced` for body text,
        // and that design REPLACES a custom face (Visualizer drew the title in
        // SF Mono Bold until this reset). The Standard root's design is nil
        // already, so there it changes nothing.
        Text(verbatim: retro ? brand.wordmark : brand.name)
            .font(retro ? TicToolsPixelFont.font(size: fontPixel * 8) : .headline)
            .fontDesign(nil)
            .foregroundStyle(retro ? Color.clear : Color.primary)
            .lineLimit(1)
            .fixedSize()
            .overlay(alignment: .topLeading) {
                if retro {
                    PixelTitle(text: brand.wordmark, accent: brand.accent, faceShade: brand.wordmarkFace,
                               fontPixel: fontPixel)
                }
            }
            // The cell's 8th row is empty; one font pixel on top centres the caps.
            .padding(.top, retro ? fontPixel : 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: brand.name))
            .accessibilityAddTraits(.isHeader)
    }
}

/// The app's header: its logo next to the wordmark. The logo is the app's own
/// view and may itself follow `\.visualTheme` (e.g. a pixel sprite in Retro).
public struct ThemedBrandHeader<Logo: View>: View {
    private let brand: TicToolsBrand?
    private let logo: Logo

    public init(brand: TicToolsBrand? = nil, @ViewBuilder logo: () -> Logo) {
        self.brand = brand
        self.logo = logo()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 8) {
            logo.accessibilityHidden(true)
            TicToolsWordmark(brand: brand)
        }
    }
}

// MARK: - Drawing

/// Pure title geometry, shared by the view and the tests.
public enum PixelTitleGeometry {
    /// The face blocks for `text` at `fontPixel` points per font pixel, or nil
    /// when the pixel face is unavailable.
    @MainActor
    public static func blocks(for text: String, fontPixel: CGFloat) -> [RetroTitlePixels.Block]? {
        guard TicToolsPixelFont.isAvailable else { return nil }
        return BlockCache.blocks(text, fontPixel)
    }

    /// Layout width of the face: every character advances one 8-pixel cell.
    public static func width(for text: String, fontPixel: CGFloat) -> CGFloat {
        CGFloat(text.count) * fontPixel * 8
    }

    @MainActor
    private enum BlockCache {
        struct Key: Hashable { let text: String; let fontPixel: CGFloat }
        static var cache: [Key: [RetroTitlePixels.Block]] = [:]

        static func blocks(_ text: String, _ fontPixel: CGFloat) -> [RetroTitlePixels.Block] {
            let key = Key(text: text, fontPixel: fontPixel)
            if let hit = cache[key] { return hit }
            let font = CTFontCreateWithName(TicToolsPixelFont.postScriptName as CFString, 8, nil)
            let made = RetroTitlePixels.blocks(for: text, font: font, fontPixel: fontPixel)
            cache[key] = made
            return made
        }
    }
}

/// Outermost fade step first, so the brighter steps and the face cover it; in
/// a letter gap the gap reads accent-1, accent-2, teal-2, teal-1.
///
/// Every block, fade step and raster row is a whole point in the theme root's
/// coordinates, so at any scale the device pixels are the 1x drawing scaled up
/// whole (2×2 on Retina): crisp, never smoothed.
private struct PixelTitle: View {
    @Environment(\.displayScale) private var displayScale
    let text: String
    let accent: RetroTitlePixels.Shade
    let faceShade: RetroTitlePixels.Shade
    let fontPixel: CGFloat

    var body: some View {
        if let face = PixelTitleGeometry.blocks(for: text, fontPixel: fontPixel) {
            // Wider by the fade's reach on both sides so the outer step is not
            // clipped; the negative padding keeps the layout width.
            let reach = RetroTitlePixels.fadeReach
            let tealFade = RetroTitlePixels.fade(RetroTitlePixels.teal).map(\.color)
            let accentFade = RetroTitlePixels.fade(accent).map(\.color)
            let faceColor = faceShade.color
            let scale = max(displayScale, 1)
            GeometryReader { proxy in
                // Layout can place the title between points (centring, a
                // half-point padding). Its layer then sits on the nearest
                // DEVICE pixel, so the drawing is shifted from there onto the
                // nearest whole point: the same point at 1x and 2x, so 2x is
                // the 1x title scaled 2×2. The raster rows use the drawn
                // origin in the root's space (one raster, never a second
                // pattern at another phase).
                let window = proxy.frame(in: .global).origin
                let layer = CGPoint(x: (window.x * scale).rounded() / scale, y: (window.y * scale).rounded() / scale)
                let snapX = window.x.rounded() - layer.x, snapY = window.y.rounded() - layer.y
                let originY = proxy.frame(in: .named(RetroScanlines.space)).minY + (window.y.rounded() - window.y)
                Canvas(opaque: false, rendersAsynchronously: false) { canvas, size in
                    var context = canvas
                    context.translateBy(x: snapX, y: snapY)
                    func path(dx: CGFloat) -> Path {
                        var path = Path()
                        for b in face {
                            path.addRect(CGRect(x: b.x + reach + dx, y: b.y, width: b.w, height: b.h))
                        }
                        return path
                    }
                    for step in (0..<RetroTitlePixels.fadeKeep.count).reversed() {
                        let dx = RetroTitlePixels.stepOffset(step)
                        context.fill(path(dx: dx), with: .color(accentFade[step]))
                        context.fill(path(dx: -dx), with: .color(tealFade[step]))
                    }
                    let facePath = path(dx: 0)
                    context.fill(facePath, with: .color(faceColor))
                    var lines = Path()
                    for y in RetroScanlines.rows(originY: Double(originY), height: Double(size.height)) {
                        lines.addRect(CGRect(x: 0, y: CGFloat(y), width: size.width,
                                             height: CGFloat(RetroScanlines.thickness)))
                    }
                    var onFace = context
                    onFace.clip(to: facePath)
                    onFace.fill(lines, with: .color(Color.black.opacity(RetroScanlines.wordmarkOpacity)))
                }
            }
            .frame(width: PixelTitleGeometry.width(for: text, fontPixel: fontPixel) + 2 * reach,
                   height: fontPixel * 8)
            .padding(.horizontal, -reach)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else {
            // No pixel face (should not happen in an app): the plain face.
            Text(verbatim: text)
                .font(TicToolsPixelFont.font(size: fontPixel * 8))
                .fontDesign(nil)
                .foregroundStyle(faceShade.color)
                .accessibilityHidden(true)
        }
    }
}

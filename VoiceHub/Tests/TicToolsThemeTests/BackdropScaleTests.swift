import AppKit
import SwiftUI
import XCTest
import TicToolsTheme

/// visualizer #118: the Retro backdrop's wash, cool-wash and vignette radii
/// were fixed (420 / 380 / 560pt), so a small popover sat inside the accent
/// wash and the vignette never started (Visualizer's 340x212 popover: darkest
/// 18,10,26 against the #06050B floor). They now scale with the surface below
/// 660x330; at or above it the backdrop is the shipped one, pixel for pixel.
/// Offscreen renders of synthetic views only (needs macOS: SwiftUI).
@MainActor
final class BackdropScaleTests: XCTestCase {
    private var brands: [TicToolsBrand] { [.visualizer, .voiceHub, .snippetBar, .servicesHub] }
    /// Small surfaces in the suite: Visualizer's popover, Services Hub's
    /// popover, a Snippet Bar-sized panel.
    private var smallSizes: [CGSize] {
        [CGSize(width: 340, height: 212), CGSize(width: 320, height: 360), CGSize(width: 320, height: 512)]
    }
    /// At or above the reference size: the factor is 1.
    private var largeSizes: [CGSize] {
        [CGSize(width: 660, height: 330), CGSize(width: 660, height: 335), CGSize(width: 660, height: 420),
         CGSize(width: 900, height: 600), CGSize(width: 1280, height: 800)]
    }

    func testRadiusScaleFollowsTheSmallerSide() {
        XCTAssertEqual(CRTBackdropView.radiusReferenceSize, CGSize(width: 660, height: 330))
        let popover = CRTBackdropView.radiusScale(for: CGSize(width: 340, height: 212))
        XCTAssertEqual(popover, 340 / 660, accuracy: 1e-12, "width is the tighter side")
        // The radii the diagnosis measured at 5,4,9.
        XCTAssertEqual(420 * popover, 216.36, accuracy: 0.01)
        XCTAssertEqual(380 * popover, 195.76, accuracy: 0.01)
        XCTAssertEqual(560 * popover, 288.48, accuracy: 0.01)
        XCTAssertEqual(CRTBackdropView.radiusScale(for: CGSize(width: 900, height: 165)), 0.5, accuracy: 1e-12,
                       "height is the tighter side")
        for size in largeSizes {
            XCTAssertEqual(CRTBackdropView.radiusScale(for: size), 1, "\(size) keeps the full radii")
        }
        for size in [CGSize.zero, CGSize(width: 0, height: 200), CGSize(width: CGFloat.infinity, height: 400),
                     CGSize(width: CGFloat.nan, height: 400)] {
            XCTAssertEqual(CRTBackdropView.radiusScale(for: size), 1, "\(size) is not a measured surface")
        }
    }

    /// Small Retro surfaces reach the floor like large ones do.
    func testSmallRetroSurfacesReachTheDarkFloor() throws {
        let floor = RetroTitlePixels.floor
        for brand in brands {
            let large = try BackdropPixels.darkest(BackdropPixels.render(CRTBackdropView(brand: brand),
                                                                         CGSize(width: 660, height: 335)))
            for size in smallSizes {
                let dark = try BackdropPixels.darkest(BackdropPixels.render(CRTBackdropView(brand: brand), size))
                let label = "\(brand.id) \(Int(size.width))x\(Int(size.height)) darkest \(dark)"
                XCTAssertLessThanOrEqual(dark.r, Double(floor.r) + 4, label)
                XCTAssertLessThanOrEqual(dark.g, Double(floor.g) + 4, label)
                XCTAssertLessThanOrEqual(dark.b, Double(floor.b) + 4, label)
                XCTAssertEqual(dark.luma, large.luma, accuracy: 4, "\(label) vs 660x335 \(large)")
            }
        }
    }

    /// Large Retro surfaces are exactly the shipped backdrop.
    func testLargeRetroSurfacesArePixelIdenticalToTheFixedRadii() throws {
        for brand in brands {
            for size in largeSizes {
                let now = try BackdropPixels.render(CRTBackdropView(brand: brand), size)
                let before = try BackdropPixels.render(FixedRadiiBackdrop(brand: brand), size)
                XCTAssertEqual(now.bytes, before.bytes, "\(brand.id) \(Int(size.width))x\(Int(size.height))")
            }
        }
        // The probe: below the reference size the two differ (the fix is live).
        let small = CGSize(width: 340, height: 212)
        XCTAssertNotEqual(try BackdropPixels.render(CRTBackdropView(brand: .visualizer), small).bytes,
                          try BackdropPixels.render(FixedRadiiBackdrop(brand: .visualizer), small).bytes)
    }

    /// Standard draws nothing at any size, small or large.
    func testStandardIsPixelIdenticalAtEverySize() throws {
        func sample(_ size: CGSize) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sessions").font(.headline)
                Text("Body copy in the system font.")
                Rectangle().fill(Color.accentColor).frame(width: 60, height: 8)
            }
            .padding(12)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        for size in smallSizes + largeSizes {
            let bare = try BackdropPixels.render(sample(size), size, darkScheme: false)
            for brand in brands {
                let rooted = try BackdropPixels.render(sample(size).themeRoot(brand: brand, theme: .standard),
                                                       size, darkScheme: false)
                XCTAssertEqual(bare.bytes, rooted.bytes, "\(brand.id) \(Int(size.width))x\(Int(size.height))")
            }
        }
    }

    /// The whole Retro root (backdrop + glass) on the small popover is dark too.
    func testRetroRootOnASmallPopoverReachesTheDarkFloor() throws {
        let size = CGSize(width: 340, height: 212)
        let floor = RetroTitlePixels.floor
        for brand in brands {
            let view = Color.clear.frame(width: size.width, height: size.height)
                .themeRoot(brand: brand, theme: .retro, allowsSweep: false)
            let dark = try BackdropPixels.darkest(BackdropPixels.render(view, size))
            XCTAssertLessThanOrEqual(dark.b, Double(floor.b) + 4, "\(brand.id) darkest \(dark)")
        }
    }
}

/// The backdrop before #118, value for value: the same layers with the fixed
/// radii. The reference large surfaces must still match exactly.
private struct FixedRadiiBackdrop: View {
    let brand: TicToolsBrand

    var body: some View {
        let style = brand.backdrop
        ZStack {
            CRTPalette.floor
            RadialGradient(colors: [brand.accentColor.opacity(style.washOpacity), .clear],
                           center: style.washCenter, startRadius: 0, endRadius: style.washRadius)
            if style.coolWashOpacity > 0 {
                RadialGradient(colors: [CRTPalette.teal.opacity(style.coolWashOpacity), .clear],
                               center: UnitPoint(x: 1.0, y: 1.08), startRadius: 0, endRadius: 380)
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
            RadialGradient(colors: [.clear, .clear, Color.black.opacity(style.vignetteOpacity)],
                           center: .center, startRadius: 0, endRadius: style.vignetteRadius)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Offscreen sRGB renders at 2x, and the diagnosis probe's darkest-area read.
@MainActor
private enum BackdropPixels {
    struct Bitmap { let width: Int; let height: Int; let bytes: [UInt8] }
    struct Darkest: CustomStringConvertible {
        let r: Double, g: Double, b: Double
        var luma: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
        var description: String { String(format: "%.1f,%.1f,%.1f", r, g, b) }
    }

    static func render<V: View>(_ view: V, _ size: CGSize, darkScheme: Bool = true) throws -> Bitmap {
        let framed = view.frame(width: size.width, height: size.height)
            .environment(\.colorScheme, darkScheme ? .dark : .light)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        renderer.colorMode = .nonLinear
        let image = try XCTUnwrap(renderer.cgImage, "no render at \(size)")
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height,
                                                  bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Bitmap(width: width, height: height, bytes: bytes)
    }

    /// The darkest 8x8-pixel average on a 4-pixel grid, keeping off the outer
    /// 4pt rim (the probe's measure; a single grid line never decides it).
    static func darkest(_ image: Bitmap) -> Darkest {
        var best = Darkest(r: .infinity, g: .infinity, b: .infinity)
        for y in stride(from: 8, to: image.height - 16, by: 4) {
            for x in stride(from: 8, to: image.width - 16, by: 4) {
                var sums = [0, 0, 0]
                for dy in 0..<8 {
                    for dx in 0..<8 {
                        let i = ((y + dy) * image.width + x + dx) * 4
                        for c in 0..<3 { sums[c] += Int(image.bytes[i + c]) }
                    }
                }
                let area = Darkest(r: Double(sums[0]) / 64, g: Double(sums[1]) / 64, b: Double(sums[2]) / 64)
                if area.luma < best.luma { best = area }
            }
        }
        return best
    }
}

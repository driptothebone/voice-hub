import AppKit
import CryptoKit
import XCTest
@testable import VoiceCore

final class MenuBarIconTests: XCTestCase {
    typealias Icon = MenuBarIcon

    func testGlyphPriorityMatchesTheAppStates() {
        XCTAssertEqual(Icon.Glyph.allCases, [.idle, .recording, .working, .speaking, .paused])
        let playback: [PlaybackState] = [.idle, .generating, .playing, .paused]
        let expected: [Icon.Glyph] = [.idle, .working, .speaking, .paused]
        for (state, glyph) in zip(playback, expected) {
            XCTAssertEqual(Icon.glyph(stt: .idle, playback: state), glyph)
            XCTAssertEqual(Icon.glyph(stt: .recording, playback: state), .recording, "recording beats everything")
            XCTAssertEqual(Icon.glyph(stt: .transcribing, playback: state), .working)
        }
    }

    /// Coloured by default in Retro; the existing switch turns it to template.
    func testColourFollowsTheThemeAndTheColourSwitch() {
        XCTAssertEqual(Icon.treatment(MenuBarIconStyle(theme: .retro, coloured: true)), .coloured)
        XCTAssertEqual(Icon.treatment(MenuBarIconStyle(theme: .retro, coloured: false)), .monochromeTemplate)
        XCTAssertEqual(Icon.treatment(MenuBarIconStyle(theme: .standard, coloured: true)), .monochromeTemplate)
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.MenuBarIconTests")
        defer { ThrowawayDefaults.remove(suite) }
        XCTAssertEqual(Icon.treatment(MenuBarIconStyle.resolve(defaults: defaults)), .coloured,
                       "fresh install: Retro, coloured")
    }

    func testAllStatesKeepTheSameSquareCell() {
        for glyph in Icon.Glyph.allCases {
            XCTAssertEqual(Icon.width(glyph), 18, "no state may widen the popover's status-item anchor")
        }
    }

    func testRecordingIsWaveformOnlyInEveryPhaseAndLevel() {
        for phase in 0..<Icon.phaseCount {
            for level: Float? in [nil, 0, 0.5, 1, .nan] {
                let sprite = Icon.sprite(.recording, phase: phase, level: level)
                XCTAssertEqual(sprite.rects.count, 5)
                XCTAssertTrue(sprite.rects.allSatisfy { $0.part > 0 }, "no duplicate app microphone while macOS shows its own indicator")
                XCTAssertEqual(sprite.width, Icon.sprite(.idle).width)
            }
        }
    }

    func testEverySpriteIsOnOneGridInsideItsCellWithMargins() {
        for glyph in Icon.Glyph.allCases {
            for phase in 0..<Icon.phaseCount {
                for level: Float? in [nil, 0, 0.5, 1] {
                    let sprite = Icon.sprite(glyph, phase: phase, level: level)
                    XCTAssertEqual(sprite.width, Icon.width(glyph))
                    XCTAssertFalse(sprite.rects.isEmpty)
                    for r in sprite.rects {
                        XCTAssertTrue(r.w > 0 && r.h > 0 && r.x >= 2 && r.y >= 2, "\(glyph) \(r)")
                        XCTAssertLessThanOrEqual(r.maxX, sprite.width - 2, "\(glyph) keeps a right margin")
                        XCTAssertLessThanOrEqual(r.maxY, Icon.height - 2, "\(glyph) keeps a bottom margin")
                    }
                }
            }
        }
        XCTAssertEqual(Icon.sprite(.recording, level: 1).rects.map(\.maxX).max(), Icon.width(.recording) - 2,
                       "waveform keeps the same 2pt margins as other states")
    }

    func testStrokesAreOnePointContoursBarsAndTrack() {
        let recording = Icon.sprite(.recording, phase: 1).rects.filter { $0.part > 0 }
        XCTAssertEqual(recording.count, 5)
        XCTAssertTrue(recording.allSatisfy { $0.w == 2 && $0.h <= Icon.maximumBar })
        XCTAssertEqual(Icon.maximumBar, 14, "round 4: slightly bigger than v7's 12")
        XCTAssertEqual(Icon.recordingShapes.flatMap { $0 }.max(), Icon.maximumBar)
        XCTAssertTrue(Icon.sprite(.working).rects.allSatisfy { $0.h == 3 }, "round 4: thicker loading track")
        XCTAssertTrue(Icon.sprite(.idle).rects.allSatisfy { $0.w == 1 && $0.h == 1 })
    }

    /// The bars bounce in v7's pattern and their height follows the live level.
    func testRecordingBarsFollowTheLiveInputLevel() {
        for phase in 0..<Icon.phaseCount {
            XCTAssertEqual(Icon.recordingBars(level: 0, phase: phase), Array(repeating: Icon.minimumBar, count: 5),
                           "silence: a row of stubs, never a bare mic")
            XCTAssertEqual(Icon.recordingBars(level: 1, phase: phase), Icon.recordingShapes[phase],
                           "full level: v7's pattern")
            XCTAssertEqual(Icon.recordingBars(level: 3, phase: phase), Icon.recordingShapes[phase], "clamped")
            XCTAssertEqual(Icon.recordingBars(level: .nan, phase: phase), Array(repeating: Icon.minimumBar, count: 5))
            let quiet = Icon.recordingBars(level: 0.3, phase: phase)
            let loud = Icon.recordingBars(level: 0.8, phase: phase)
            XCTAssertTrue(zip(quiet, loud).allSatisfy { $0 <= $1 }, "louder is never shorter")
            XCTAssertGreaterThan(loud.reduce(0, +), quiet.reduce(0, +))
        }
        XCTAssertNotEqual(Icon.recordingBars(level: 0.8, phase: 0), Icon.recordingBars(level: 0.8, phase: 1),
                          "the bars bounce between phases")
        let live = Icon.sprite(.recording, phase: 2, level: 0.5).rects.filter { $0.part > 0 }.map(\.h)
        XCTAssertEqual(live, Icon.recordingBars(level: 0.5, phase: 2))
    }

    func testAnimatedLoopsNeverRepeatAFrameBackToBack() {
        for glyph in Icon.Glyph.allCases where Icon.phaseInterval(glyph) != nil {
            for phase in 0..<Icon.phaseCount {
                XCTAssertNotEqual(Icon.sprite(glyph, phase: phase), Icon.sprite(glyph, phase: phase + 1),
                                  "\(glyph) phase \(phase)")
            }
        }
        XCTAssertNil(Icon.phaseInterval(.idle))
    }

    /// v7's palette: full red ink, Idle's muted red, the unlit track.
    func testColoursAreTheV7Palette() {
        func rgb(_ c: NSColor) -> [Int] {
            let s = c.usingColorSpace(.sRGB)!
            return [s.redComponent, s.greenComponent, s.blueComponent].map { Int(($0 * 255).rounded()) }
        }
        XCTAssertEqual(rgb(Icon.color(.ink, treatment: .coloured)), [255, 46, 77])
        XCTAssertEqual(rgb(Icon.color(.rest, treatment: .coloured)), [171, 77, 91])
        XCTAssertEqual(rgb(Icon.color(.dim, treatment: .coloured)), [190, 100, 110])
        XCTAssertTrue(Icon.sprite(.idle).rects.allSatisfy { $0.tone == .rest })
        XCTAssertEqual(Icon.color(.dim, treatment: .monochromeTemplate).alphaComponent, Icon.templateDimAlpha)
    }

    /// The popover header's Retro icon is the Idle mic, in red — same pixels.
    func testHeaderIconIsTheIdleMicInRed() {
        let header = Icon.headerSprite(), idle = Icon.sprite(.idle)
        XCTAssertEqual(header.width, idle.width)
        XCTAssertEqual(header.rects.map { [$0.x, $0.y, $0.w, $0.h] }, idle.rects.map { [$0.x, $0.y, $0.w, $0.h] })
        XCTAssertTrue(header.rects.allSatisfy { $0.tone == .ink })
    }

    func testRenderedImageIsTheExactSpriteAtOneAndTwoX() throws {
        let sprite = Icon.sprite(.recording, phase: 2, level: 0.6)
        for treatment in [Icon.Treatment.coloured, .monochromeTemplate] {
            let image = Icon.image(sprite, treatment: treatment)
            XCTAssertEqual(image.isTemplate, treatment == .monochromeTemplate)
            for scale in [1, 2] {
                let alpha = try rasterAlpha(image, scale: scale)
                for y in 0..<(Icon.height * scale) {
                    for x in 0..<(sprite.width * scale) {
                        let covered = sprite.rects.contains {
                            (x / scale) >= $0.x && (x / scale) < $0.maxX && (y / scale) >= $0.y && (y / scale) < $0.maxY
                        }
                        XCTAssertEqual(alpha[y * sprite.width * scale + x], covered ? 255 : 0,
                                       "@\(scale)x (\(x),\(y)) is a hard pixel, no smoothing")
                    }
                }
            }
        }
    }

    func testDelegateKeepsTheStatusItemAndPopoverAnchorFixed() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/VoiceCore/VoiceAppDelegate.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let lengthWrites = text.split(separator: "\n").filter {
            $0.contains("statusItem.length =") || $0.contains("statusItem(withLength:")
        }
        XCTAssertEqual(lengthWrites.count, 3, "creation and both theme update paths must be checked")
        XCTAssertTrue(lengthWrites.allSatisfy { $0.contains("NSStatusItem.squareLength") })
        XCTAssertTrue(text.contains("popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)"))
        for glyph in Icon.Glyph.allCases {
            for phase in 0..<Icon.phaseCount {
                XCTAssertEqual(Icon.image(Icon.sprite(glyph, phase: phase), treatment: .coloured).size,
                               NSSize(width: 18, height: 18))
            }
        }
    }

    func testStandardIdleAndRecordingShareHardPixelColumnsAndCell() throws {
        let frames = [VoiceAppDelegate.drawLogo()] + (0..<VoiceAppDelegate.waveLevels).flatMap {
            VoiceAppDelegate.prerenderWaveFrames(level: CGFloat($0) / CGFloat(VoiceAppDelegate.waveLevels - 1))
        }
        for (index, image) in frames.enumerated() {
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            XCTAssertTrue(image.isTemplate)
            for scale in [1, 2] {
                let alpha = try rasterAlpha(image, scale: scale)
                XCTAssertTrue(alpha.allSatisfy { $0 == 0 || $0 == 255 }, "frame \(index) @\(scale)x must use whole-point hard pixels")
                let occupiedColumns = Set(alpha.indices.filter { alpha[$0] > 0 }.map { ($0 % (18 * scale)) / scale })
                XCTAssertEqual(occupiedColumns, Set([2, 3, 5, 6, 8, 9, 11, 12, 14, 15]),
                               "frame \(index) @\(scale)x must retain the same centered five waveform bars, without clipping")
            }
        }
    }

    func testSpeakingHasFourDistinctRenderedPhasesAndPausedIsStatic() throws {
        XCTAssertEqual(Icon.phaseCount, 4)
        XCTAssertEqual(Icon.phaseInterval(.speaking), 1.0 / 8.0)
        XCTAssertEqual(Icon.phaseInterval(.working), 1.0 / 8.0)
        XCTAssertNil(Icon.phaseInterval(.paused))
        XCTAssertNotEqual(Icon.sprite(.paused), Icon.sprite(.idle))
        XCTAssertEqual(Icon.sprite(.paused), Icon.sprite(.paused, phase: 3))
        XCTAssertEqual(Icon.sprite(.speaking, phase: -1), Icon.sprite(.speaking, phase: 3))
        XCTAssertEqual(Icon.sprite(.speaking, phase: 4), Icon.sprite(.speaking, phase: 0))
        for treatment in [Icon.Treatment.coloured, .monochromeTemplate] {
            for scale in [1, 2] {
                let images = (0..<Icon.phaseCount).map { Icon.image(Icon.sprite(.speaking, phase: $0), treatment: treatment) }
                XCTAssertTrue(images.allSatisfy { $0.size == NSSize(width: 18, height: 18) })
                XCTAssertTrue(images.allSatisfy { $0.isTemplate == (treatment == .monochromeTemplate) })
                // In colour the wave changes RGB, so compare full pixels, not alpha alone.
                let frames = try images.map { try rasterPixels($0, scale: scale) }
                XCTAssertEqual(Set(frames).count, 4, "every speaking phase must differ @\(scale)x, \(treatment)")
                for image in images {
                    let alpha = try rasterAlpha(image, scale: scale)
                    let allowed: Set<UInt8> = treatment == .coloured ? [0, 255] : [0, 150, 255]
                    XCTAssertTrue(alpha.allSatisfy { allowed.contains($0) }, "hard pixels and the existing dim alpha only")
                }
            }
        }
    }

    func testStandardArtworkRemainsIdenticalToTheApprovedBase() throws {
        // Pin only Standard drawing code, not unrelated delegate/window plumbing.
        // adc3afd: pixel-identical logo, waveform, busy, speaker and pause artwork.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/VoiceCore/VoiceAppDelegate.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let drawings = try XCTUnwrap(text.components(separatedBy:
            "    // MARK: - Custom-drawn icons (ported from Open-Wispr, MIT)\n").dropFirst().first)
            .components(separatedBy: "    // MARK: - Popover")[0]
        let digest = SHA256.hash(data: Data(drawings.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "7b2b54e3b7165782c34a04eac24d8dcdfec666dd86eee16f7a6f6c6a163c408f")
    }

    private func rasterPixels(_ image: NSImage, scale: Int) throws -> Data {
        let rep = try raster(image, scale: scale)
        return Data(bytes: try XCTUnwrap(rep.bitmapData), count: rep.bytesPerRow * rep.pixelsHigh)
    }

    private func rasterAlpha(_ image: NSImage, scale: Int) throws -> [UInt8] {
        let rep = try raster(image, scale: scale)
        let data = try XCTUnwrap(rep.bitmapData)
        return (0..<(rep.pixelsWide * rep.pixelsHigh)).map { data[$0 * 4 + 3] }
    }

    private func raster(_ image: NSImage, scale: Int) throws -> NSBitmapImageRep {
        let w = Int(image.size.width) * scale, h = Int(image.size.height) * scale
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

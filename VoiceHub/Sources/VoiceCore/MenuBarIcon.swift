import AppKit
import TicToolsTheme

/// The Retro CRT menu-bar icon: the original pixel microphone at rest and
/// square waveform-only recording (`assets/identity/menubar/`). Standard keeps
/// Whisper-style drawings in `VoiceAppDelegate`; this file is Retro only.
///
/// Whole-point rectangles in a fixed 18×18 cell (one sprite pixel = 1pt
/// = 2×2 device pixels on Retina), with no resampling anywhere:
/// - Idle: the outline mic (also the popover header's Retro icon).
/// - Recording: five waveform bars following live input, without a duplicate mic.
/// - Working: the loading track for transcribing and generating speech.
/// - Speaking: a stepped pixel speaker with travelling sound waves.
/// - Paused: the same speaker with static pause bars.
/// All use the v7 reds, or a monochrome template when colour is off.
enum MenuBarIcon {
    enum Glyph: Equatable, CaseIterable {
        case idle, recording, working, speaking, paused
    }

    enum Treatment: Equatable { case coloured, monochromeTemplate }

    static func treatment(_ style: MenuBarIconStyle) -> Treatment {
        style.usesColour ? .coloured : .monochromeTemplate
    }

    /// Recording beats everything; transcribing also takes priority over playback.
    /// Generating is busy, but only actual playback speaks.
    static func glyph(stt: STTState, playback: PlaybackState) -> Glyph {
        switch stt {
        case .recording: return .recording
        case .transcribing: return .working
        case .idle: break
        }
        switch playback {
        case .generating: return .working
        case .playing: return .speaking
        case .paused: return .paused
        case .idle: return .idle
        }
    }

    static let height = 18
    static let phaseCount = 4

    /// Seconds per animation phase; nil for a static glyph. Recording ticks a
    /// little faster so the bars follow the voice.
    static func phaseInterval(_ glyph: Glyph) -> TimeInterval? {
        switch glyph {
        case .recording: return 1.0 / 12.0
        case .working, .speaking: return 1.0 / 8.0
        case .idle, .paused: return nil
        }
    }

    static func width(_ glyph: Glyph) -> Int {
        // A state change must not resize the status item anchoring the popover.
        18
    }

    // MARK: - Sprite model

    /// `ink` = the state's full colour, `rest` = Idle's muted red, `dim` = the
    /// unlit loading track.
    enum Tone: Equatable { case ink, rest, dim }

    /// One filled rectangle in sprite pixels, origin top-left. `part` 0 is the
    /// mic; 1–5 are the recording bars.
    struct Rect: Equatable {
        let x, y, w, h: Int
        var tone: Tone = .ink
        var part = 0
        var maxX: Int { x + w }
        var maxY: Int { y + h }
    }

    struct Sprite: Equatable {
        let width: Int
        let rects: [Rect]
    }

    /// The owner-approved 16×16 pixel microphone (identity round 3, v7),
    /// inset by one pixel into the 18-point cell. D = contour; L/B = fill.
    private static let mic = [
        "................", "......DDDD......", ".....DLLLLD.....", ".....DBBBBD.....",
        ".....DLLLLD.....", ".....DBBBBD.....", ".....DLLLLD.....", "..D..DBBBBD..D..",
        "..D..DBBBBD..D..", "..D...DDDD...D..", "...D........D...", "....DD....DD....",
        "......DDDD......", ".......DD.......", ".....DDDDDD.....", "................",
    ]

    private static func micRects(tone: Tone) -> [Rect] {
        var rects: [Rect] = []
        for (y, row) in mic.enumerated() {
            for (x, cell) in row.enumerated() where cell == "D" {
                rects.append(Rect(x: x + 1, y: y + 1, w: 1, h: 1, tone: tone))
            }
        }
        return rects
    }

    /// A stepped, one-point contour in the same pixel language as the v7 mic.
    /// The horn stays still; only the two wave contours change tone.
    private static func speakerRects(tone: Tone) -> [Rect] {
        [Rect(x: 2, y: 7, w: 3, h: 1, tone: tone),
         Rect(x: 2, y: 8, w: 1, h: 2, tone: tone),
         Rect(x: 2, y: 10, w: 3, h: 1, tone: tone),
         Rect(x: 5, y: 6, w: 1, h: 1, tone: tone),
         Rect(x: 6, y: 5, w: 1, h: 1, tone: tone),
         Rect(x: 7, y: 4, w: 1, h: 1, tone: tone),
         Rect(x: 8, y: 3, w: 1, h: 12, tone: tone),
         Rect(x: 5, y: 11, w: 1, h: 1, tone: tone),
         Rect(x: 6, y: 12, w: 1, h: 1, tone: tone),
         Rect(x: 7, y: 13, w: 1, h: 1, tone: tone)]
    }

    /// Five bars fit the square cell with 2pt margins. Keep the approved 14pt
    /// maximum height and whole-point strokes while removing the extra mic.
    /// Live recording scales them by the measured input level, so the bars
    /// bounce in the approved pattern and their height follows the voice.
    static let recordingShapes: [[Int]] = [
        [2, 9, 12, 6, 4], [5, 11, 14, 8, 2],
        [9, 13, 7, 11, 6], [4, 8, 12, 9, 5],
    ]
    /// Shortest bar: silence still shows a row of 2-point stubs, so Recording
    /// remains visibly different from the resting microphone.
    static let minimumBar = 2
    static let maximumBar = 14

    /// Five bar heights for a live input `level` (0…1) at `phase`.
    static func recordingBars(level: Float, phase: Int) -> [Int] {
        let p = ((phase % phaseCount) + phaseCount) % phaseCount
        let gain = Double(max(0, min(1, level.isFinite ? level : 0)))
        return recordingShapes[p].map { shape in
            let scaled = Int((Double(shape) * gain).rounded())
            return max(minimumBar, min(maximumBar, scaled))
        }
    }

    /// `level` drives Recording's bars; nil shows the illustrative full-scale
    /// pattern (previews, tests).
    static func sprite(_ glyph: Glyph, phase: Int = 0, level: Float? = nil) -> Sprite {
        let p = ((phase % phaseCount) + phaseCount) % phaseCount
        var rects: [Rect]
        switch glyph {
        case .idle:
            rects = micRects(tone: .rest)
        case .recording:
            rects = []
            let bars = level.map { recordingBars(level: $0, phase: p) } ?? recordingShapes[p]
            for (i, h) in bars.enumerated() where h > 0 {
                rects.append(Rect(x: 2 + i * 3, y: 9 - h / 2, w: 2, h: h, part: i + 1))
            }
        case .speaking:
            rects = speakerRects(tone: .ink)
            // Four phases move the bright pulse from the inner to outer wave.
            // Dim contours remain legible with the template alpha treatment too.
            let inner: Tone = [false, true, true, false][p] ? .ink : .dim
            let outer: Tone = [false, false, true, true][p] ? .ink : .dim
            rects += [Rect(x: 11, y: 6, w: 1, h: 1, tone: inner),
                      Rect(x: 12, y: 7, w: 1, h: 4, tone: inner),
                      Rect(x: 11, y: 11, w: 1, h: 1, tone: inner),
                      Rect(x: 13, y: 4, w: 1, h: 1, tone: outer),
                      Rect(x: 14, y: 5, w: 1, h: 1, tone: outer),
                      Rect(x: 15, y: 6, w: 1, h: 6, tone: outer),
                      Rect(x: 14, y: 12, w: 1, h: 1, tone: outer),
                      Rect(x: 13, y: 13, w: 1, h: 1, tone: outer)]
        case .paused:
            rects = speakerRects(tone: .rest)
            rects += [Rect(x: 11, y: 6, w: 2, h: 6, tone: .rest),
                      Rect(x: 14, y: 6, w: 2, h: 6, tone: .rest)]
        case .working:
            // v7's 14-point track, 3 points thick since round 4 (owner: "the
            // loading bar maybe slightly thicker"); a 3-point highlight steps along it.
            rects = [Rect(x: 2, y: 8, w: 14, h: 3, tone: .dim),
                     Rect(x: 2 + [0, 4, 8, 11][p], y: 8, w: 3, h: 3)]
        }
        return Sprite(width: width(glyph), rects: rects)
    }

    /// The popover header's Retro icon: the Idle (resting) mic, in the full v7
    /// red rather than Idle's muted menu-bar red (spec: "coloured red").
    static func headerSprite() -> Sprite {
        let idle = sprite(.idle)
        return Sprite(width: idle.width, rects: idle.rects.map {
            Rect(x: $0.x, y: $0.y, w: $0.w, h: $0.h, tone: .ink, part: $0.part)
        })
    }

    // MARK: - Rendering

    /// v7 colour palette (`generate.py`): ink #FF2E4D, Idle's muted red
    /// #AB4D5B, the unlit track #BE646E.
    static let inkRGB = (r: 255, g: 46, b: 77)
    static let restRGB = (r: 171, g: 77, b: 91)
    static let dimRGB = (r: 190, g: 100, b: 110)
    /// The template track's opacity: template images use alpha only, so the
    /// highlight stays visible against a 150/255 track (v7).
    static let templateDimAlpha: CGFloat = 150.0 / 255.0

    static func color(_ tone: Tone, treatment: Treatment) -> NSColor {
        guard treatment == .coloured else {
            return NSColor.black.withAlphaComponent(tone == .dim ? templateDimAlpha : 1)
        }
        let c = tone == .ink ? inkRGB : tone == .rest ? restRGB : dimRGB
        return NSColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }

    /// A crisp NSImage of `sprite`: whole-point fills, so each sprite pixel is
    /// exactly 1×1 device pixels at 1x and 2×2 at 2x.
    static func image(_ sprite: Sprite, treatment: Treatment) -> NSImage {
        let size = NSSize(width: sprite.width, height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            NSGraphicsContext.current?.shouldAntialias = false
            for rect in sprite.rects {
                color(rect.tone, treatment: treatment).setFill()
                NSRect(x: rect.x, y: rect.y, width: rect.w, height: rect.h).fill(using: .copy)
            }
            return true
        }
        image.isTemplate = treatment == .monochromeTemplate
        image.accessibilityDescription = "Voice Hub"
        return image
    }
}

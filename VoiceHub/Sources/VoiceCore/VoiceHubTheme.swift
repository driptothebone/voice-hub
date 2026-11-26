import AppKit
import SwiftUI
import TicToolsTheme

// Voice Hub's side of the shared tic-tools look. The look itself (backdrop,
// title, scanlines, sweep, controls, status tones, the Appearance section)
// is the vendored kit in Sources/TicToolsTheme; this file holds only what is
// Voice Hub's own: the brand, the menu-bar icon policy, the Retro console's
// signal state and the header logo.

extension TicToolsBrand {
    /// The brand every Voice Hub surface roots its theme in.
    static let app = TicToolsBrand.voiceHub
}

/// Icon presentation policy; Standard ignores the colour preference.
struct MenuBarIconStyle: Equatable {
    static let colouredDefaultsKey = "interface.colouredMenuBarIcon"
    let theme: VisualTheme
    let coloured: Bool
    var usesColour: Bool { theme == .retro && coloured }

    /// A missing or unknown stored theme is Retro (the kit's rule).
    static func resolve(defaults: UserDefaults) -> Self {
        let theme = ThemePreferences.resolve(defaults: defaults).theme
        let coloured = defaults.object(forKey: colouredDefaultsKey) as? Bool ?? true
        return Self(theme: theme, coloured: coloured)
    }
}

/// Presentation-only status arbitration. Recording always wins over playback
/// and queued work; the meter itself shows measured microphone level only.
/// Each state maps to a semantic status tone, never the accent.
enum CRTSignalState: Equatable {
    case standby, recording, processing, speaking, paused

    static func resolve(stt: STTState, playback: PlaybackState) -> Self {
        if stt == .recording { return .recording }
        if stt == .transcribing || playback == .generating { return .processing }
        if playback == .playing { return .speaking }
        if playback == .paused { return .paused }
        return .standby
    }

    /// The console word. Words only: the dot and the cursor are drawn
    /// (`SignalGlyph`, the blinking `_`), never typed into the string.
    var label: LocalizedStringKey {
        switch self {
        case .standby: return "STANDBY"
        case .recording: return "REC"
        case .processing: return "PROCESSING"
        case .speaking: return "SPEAKING"
        case .paused: return "PAUSED"
        }
    }

    /// What VoiceOver reads ("REC" alone reads poorly).
    var accessibilityLabel: LocalizedStringKey {
        switch self {
        case .standby: return "Standby"
        case .recording: return "Recording"
        case .processing: return "Processing"
        case .speaking: return "Speaking"
        case .paused: return "Paused"
        }
    }

    /// Recording = problem red, working = warning amber, playing = good,
    /// idle or paused = off.
    var tone: StatusTone {
        switch self {
        case .recording: return .problem
        case .processing: return .warning
        case .speaking: return .good
        case .standby, .paused: return .off
        }
    }

    /// The mark before the word (owner spec 2026-10-05): the REC dot, lit
    /// while recording and tarnished (unlit) on standby; a steady green dot
    /// while speaking; pause bars when paused; none while processing, whose
    /// cue is the cursor after the word. Never the kit's cross.
    var glyph: SignalGlyph.Kind {
        switch self {
        case .standby: return .tarnishedDot
        case .recording: return .dot(.problem)
        case .processing: return .none
        case .speaking: return .dot(.good)
        case .paused: return .pause
        }
    }

    /// Recording blinks its dot; processing blinks its `_` cursor.
    var blinks: Bool { self == .recording || self == .processing }

    /// Whether the blinking part is lit `elapsed` seconds into the blink:
    /// on for `half`, off for `half` (a ~1 Hz REC lamp). Reduce Motion keeps
    /// it steadily lit. The 1 ms nudge keeps a timeline tick that lands a
    /// hair early on a boundary from rounding into the previous half.
    static let blinkHalfPeriod: TimeInterval = 0.5

    static func blinkLit(elapsed: TimeInterval, reduceMotion: Bool,
                         half: TimeInterval = blinkHalfPeriod) -> Bool {
        if reduceMotion || !elapsed.isFinite || elapsed < 0 { return true }
        return Int((elapsed + 0.001) / half) % 2 == 0
    }
}

/// The Retro console's status: glyph + word in the state's tone, with the
/// REC dot or the PROCESSING cursor blinking (static under Reduce Motion).
/// App-owned, so the kit's `StatusIndicator` cross never shows here.
struct ConsoleSignalLabel: View {
    let state: CRTSignalState

    var body: some View {
        Blinking(active: state.blinks) { lit in row(lit: lit) }
    }

    private func row(lit: Bool) -> some View {
        let color = state.tone.color(in: .retro)
        return HStack(spacing: 6) {
            SignalGlyph(kind: state.glyph, lit: lit)
            HStack(spacing: 0) {
                Text(state.label)
                if state == .processing {
                    Text(verbatim: "_").opacity(lit ? 1 : 0)
                }
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .shadow(color: color.opacity(state == .standby || state == .paused ? 0 : 0.35), radius: 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(state.accessibilityLabel))
    }
}

/// Hands `content` the blink phase (`CRTSignalState.blinkLit`): alternating
/// while `active`, always lit when inactive, under Reduce Motion, or in a
/// RenderCheck still.
struct Blinking<Content: View>: View {
    var active = true
    @ViewBuilder let content: (Bool) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.consoleBlinkFrozen) private var frozen
    @State private var start = Date()

    var body: some View {
        if active && !reduceMotion && !frozen {
            TimelineView(.periodic(from: start, by: CRTSignalState.blinkHalfPeriod)) { context in
                content(CRTSignalState.blinkLit(elapsed: context.date.timeIntervalSince(start),
                                                reduceMotion: false))
            }
        } else {
            content(true)
        }
    }
}

/// The STT card's "Recording" badge (owner: no cross anywhere for
/// recording). Retro: the console's red REC lamp, blinking (steady under
/// Reduce Motion). Standard: a red record dot SF Symbol, steady — the kit's
/// problem symbol is a cross (`xmark.circle.fill`).
struct RecordingBadge: View {
    @Environment(\.visualTheme) private var theme
    static let standardSymbol = "record.circle.fill"

    var body: some View {
        let retro = theme.isRetro
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            // Both marks stay in the tree; only one is visible.
            ZStack {
                Image(systemName: Self.standardSymbol)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(StatusTone.problem.color)
                    .opacity(retro ? 0 : 1)
                Blinking(active: retro) { lit in SignalGlyph(kind: .dot(.problem), lit: lit) }
                    .opacity(retro ? 1 : 0)
            }
            .frame(width: 7, height: 7)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            .accessibilityHidden(true)
            Text("Recording").foregroundStyle(StatusTone.problem.color(in: theme))
        }
        .accessibilityElement(children: .combine)
    }
}

/// The console's pixel marks, 7×7 on whole points, in a fixed slot so the
/// word never shifts between states.
struct SignalGlyph: View {
    enum Kind: Equatable {
        /// A lamp in the tone; `lit: false` shows it tarnished.
        case dot(StatusTone)
        /// The REC lamp switched off.
        case tarnishedDot
        case pause
        case none
    }

    let kind: Kind
    var lit = true

    static let disc = ["..###..", ".#####.", "#######", "#######", "#######", ".#####.", "..###.."]
    static let pauseBars = ["##.##", "##.##", "##.##", "##.##", "##.##", "##.##", "##.##"]
    static let rec = StatusTone.problem.retroShade.color

    var body: some View {
        ZStack {
            switch kind {
            case .dot(let tone):
                let color = tone.retroShade.color
                if lit {
                    PixelRows(rows: Self.disc, color: color)
                        .shadow(color: color.opacity(0.6), radius: 2.5)
                } else {
                    Self.tarnished(color)
                }
            case .tarnishedDot:
                Self.tarnished(Self.rec)
            case .pause:
                PixelRows(rows: Self.pauseBars, color: StatusTone.off.retroShade.color)
            case .none:
                Color.clear
            }
        }
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
    }

    /// An unlit lamp: the dot's own red, darkened, with one dull glint.
    private static func tarnished(_ color: Color) -> some View {
        ZStack(alignment: .topLeading) {
            PixelRows(rows: disc, color: color.opacity(0.26))
            PixelRows(rows: [".", ".#"], color: CRTPalette.dim.opacity(0.55))
        }
    }
}

/// Pixels from text rows ("#" lit), one point each.
private struct PixelRows: View {
    let rows: [String]
    let color: Color

    var body: some View {
        Canvas { context, _ in
            var path = Path()
            for (y, row) in rows.enumerated() {
                for (x, ch) in row.enumerated() where ch == "#" {
                    path.addRect(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            context.fill(path, with: .color(color))
        }
        .frame(width: CGFloat(rows.map(\.count).max() ?? 0), height: CGFloat(rows.count))
    }
}

private struct ConsoleBlinkFrozenKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// RenderCheck: draw blinking console parts in their lit phase, so a
    /// still frame always shows them.
    var consoleBlinkFrozen: Bool {
        get { self[ConsoleBlinkFrozenKey.self] }
        set { self[ConsoleBlinkFrozenKey.self] = newValue }
    }
}

/// A status glyph and a short line in the tone's colour: a pixel glyph in
/// Retro, the SF Symbol in Standard (the kit's `StatusIndicator`).
struct StatusLine: View {
    @Environment(\.visualTheme) private var theme
    let tone: StatusTone
    let text: Text

    init(_ tone: StatusTone, _ text: Text) {
        self.tone = tone
        self.text = text
    }

    init(_ tone: StatusTone, _ key: LocalizedStringKey) {
        self.init(tone, Text(key))
    }

    init(_ tone: StatusTone, verbatim: String) {
        self.init(tone, Text(verbatim: verbatim))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            StatusIndicator(tone)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            text.foregroundStyle(tone.color(in: theme))
        }
    }
}

/// Work in progress: the native spinner in Standard; in Retro the pending
/// glyph (the kit has no Retro spinner, and a native one is a leftover).
/// Both stay in the tree; only one is visible.
struct WorkingIndicator: View {
    @Environment(\.visualTheme) private var theme

    var body: some View {
        ZStack {
            ProgressView().controlSize(.mini).opacity(theme.isRetro ? 0 : 1)
            StatusIndicator(.warning).opacity(theme.isRetro ? 1 : 0)
        }
        .fixedSize()
    }
}

/// The icon next to the app name (owner spec 2026-10-01): the theme's resting
/// menu-bar icon, never the Dock icon. Retro: the v7 pixel microphone (Idle
/// sprite) in red, drawn on its own 1pt grid (crisp at 1x and 2x). Standard:
/// today's 5-bar Whisper-style logo in the Voice Hub red. This is the logo
/// `ThemedBrandHeader` shows (THEME-KIT.md, "What each app supplies").
struct HeaderGlyph: View {
    let theme: VisualTheme

    static let side = CGFloat(MenuBarIcon.height)

    static func image(for theme: VisualTheme) -> NSImage {
        theme == .retro
            ? MenuBarIcon.image(MenuBarIcon.headerSprite(), treatment: .coloured)
            : VoiceAppDelegate.drawLogo()
    }

    var body: some View {
        Group {
            if theme == .retro {
                Image(nsImage: Self.image(for: .retro))
                    .interpolation(.none)
            } else {
                Image(nsImage: Self.image(for: .standard))
                    .renderingMode(.template)
                    .foregroundStyle(TicToolsBrand.app.accentColor)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .accessibilityHidden(true)
    }
}

extension View {
    /// A main-view action button: the kit's CRT button in Retro, the native
    /// large capsule button in Standard (as before the kit).
    func pillButton() -> some View {
        buttonStyle(.voiceControl).controlSize(.large).buttonBorderShape(.capsule)
    }

    /// The prominent version; `tint` recolours only Standard's fill (the
    /// Retro prominent button is always the accent).
    func pillButtonProminent(tint: Color? = nil) -> some View {
        buttonStyle(.voiceControlProminent).controlSize(.large).buttonBorderShape(.capsule)
            .font(.headline)
            .modifier(OptionalTintModifier(color: tint))
    }

    /// A main-view card: the kit's square panel with accent brackets (Retro)
    /// or soft rounded box (Standard), with Voice Hub's 14pt padding.
    func sectionCard(padding: CGFloat = 14) -> some View { themedCard(padding: padding) }
}

/// `.tint(color)` only when there is one: `.tint(nil)` would drop the root's
/// app-colour tint for the system accent.
private struct OptionalTintModifier: ViewModifier {
    let color: Color?
    func body(content: Content) -> some View {
        if let color { content.tint(color) } else { content }
    }
}

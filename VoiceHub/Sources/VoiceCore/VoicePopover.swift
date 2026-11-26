import SwiftUI
import TicToolsTheme

/// Quick-controls panel and desktop player share the same speech controls.
/// Configuration only renders in the desktop window; panel buttons navigate it.
struct VoicePopover: View {
    @EnvironmentObject var appState: VoiceAppState
    private var showSettings: Bool { hostedInWindow && appState.dashboardShowsSettings }
    private var showSettingsInitially = false
    @State private var popoverVisible = false
    /// Lives as long as the popover so Settings reopens with its last readings.
    @State private var settingsPane = SettingsPaneModel()
    /// Retro's Recent transcripts list (STTSection's button opens it).
    @State private var recentOpen = false
    /// Rendering only: the Recent list's highlighted row.
    private var recentPreviewHighlight: Int? = nil
    /// Shared route evidence for the popover footer and the desktop status.
    @ObservedObject private var speechStatus = ServerSpeechStatusModel.shared
    /// True when hosted in the Dock-mode window rather than the menu-bar popover.
    var hostedInWindow = false
    var previewVersion: String? = nil
    @AppStorage(VisualTheme.defaultsKey) private var visualTheme: VisualTheme = VisualTheme.defaultTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(hostedInWindow: Bool = false, showSettingsInitially: Bool = false, previewVersion: String? = nil,
         showRecentInitially: Bool = false) {
        self.hostedInWindow = hostedInWindow
        self.previewVersion = previewVersion
        self.showSettingsInitially = showSettingsInitially
        _recentOpen = State(initialValue: showRecentInitially)
        recentPreviewHighlight = showRecentInitially ? 1 : nil
    }

    var body: some View {
        // Read the presentation state in this body's dependency scope. The
        // button anchor is absent while closed; reading state only after that
        // anchor exists leaves the first overlay evaluation with stale state.
        let presentsRecent = recentOpen
        VStack(spacing: 0) {
            header
            if visualTheme == .retro && !showSettings { retroConsole }
            Divider()

            // The popover auto-sizes to this content (see host.sizingOptions in
            // VoiceAppDelegate), so it hugs the cards with no dead space below.
            if showSettings {
                SettingsSection(pane: settingsPane, previewVersion: previewVersion)
            } else {
                if hostedInWindow {
                    desktopPlayer
                } else {
                    VStack(spacing: 12) {
                        compactCards
                        modelNotice
                    }
                    .padding(16)
                }
            }

            if !hostedInWindow {
                Divider()
                footer
            }
        }
        .frame(width: hostedInWindow ? nil : Self.popoverWidth)
        .frame(maxWidth: hostedInWindow ? .infinity : nil, maxHeight: hostedInWindow ? .infinity : nil)
        .overlayPreferenceValue(RecentPanelAnchorKey.self) { anchors in
            if presentsRecent, let button = anchors[.button] { recentPanel(button: button, ceiling: anchors[.ceiling]) }
        }
        // The menu-bar popover stays still; the Dock-mode window may sweep.
        .themeRoot(brand: .app, allowsSweep: hostedInWindow)
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.didShowNotification)) { _ in
            guard !hostedInWindow else { return }
            popoverVisible = true
            updateMeterVisibility()
            settingsPane.prefetch()
            speechStatus.refresh(localAvailable: speechModelInstalledHere)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)) { _ in
            guard !hostedInWindow else { return }
            popoverVisible = false
            recentOpen = false
            updateMeterVisibility()
        }
        .onAppear {
            if hostedInWindow {
                if showSettingsInitially { appState.dashboardShowsSettings = true }
                popoverVisible = true
                updateMeterVisibility()
                settingsPane.prefetch()
                // Use existing route evidence; opening the desktop never probes a server.
                speechStatus.refresh(localAvailable: speechModelInstalledHere, checkServer: false)
            }
        }
        .onDisappear { if hostedInWindow { popoverVisible = false; updateMeterVisibility() } }
        .background { if hostedInWindow { ThemedWindowChrome(theme: visualTheme) } }
        .onChange(of: visualTheme) { _, _ in updateMeterVisibility(); recentOpen = false }
        .onChange(of: showSettings) { _, _ in updateMeterVisibility(); recentOpen = false }
        .onChange(of: appState.recentTranscripts.isEmpty) { _, empty in if empty { recentOpen = false } }
    }

    /// Retro's Recent list over the whole surface: a click anywhere outside
    /// it (the Recent button included) closes it, as a menu would.
    private func recentPanel(button: Anchor<CGRect>, ceiling: Anchor<CGRect>?) -> some View {
        GeometryReader { proxy in
            let entries = appState.recentTranscripts
            let placement = RecentPanelPlacement.place(button: proxy[button], container: proxy.size,
                                                       rows: entries.count,
                                                       ceiling: ceiling.map { proxy[$0].maxY } ?? 0,
                                                       heightLimit: hostedInWindow ? RecentPanelPlacement.desktopHeightLimit : nil)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { recentOpen = false }
                    .accessibilityHidden(true)
                RecentTranscriptsPanel(entries: entries, previewHighlight: recentPreviewHighlight,
                                       overflows: placement.frame.height
                                           < RecentPanelPlacement.naturalHeight(rows: entries.count),
                                       showsOrigin: hostedInWindow,
                                       relativeTime: STTSection.relativeTime,
                                       choose: { entry in
                                           appState.copyTranscript(entry)
                                           recentOpen = false
                                       },
                                       close: { recentOpen = false })
                    .frame(width: placement.frame.width, height: placement.frame.height)
                    .offset(x: placement.frame.minX, y: placement.frame.minY)
            }
        }
    }

    private func updateMeterVisibility() {
        appState.setRetroMeterVisible(popoverVisible && visualTheme == .retro && !showSettings,
                                      surface: hostedInWindow ? "window" : "popover")
    }

    private static let popoverWidth: CGFloat = 660

    private static let columnGap: CGFloat = 16
    private static let columnWidth: CGFloat = (popoverWidth - 16 * 2 - columnGap) / 2

    /// Controls are the same natural height whether the queue is empty or full.
    /// Only the tail grows; one scroll view keeps recovery reachable even at
    /// the minimum window size, without reserving space for a second viewport.
    private var desktopPlayer: some View {
        ScrollView {
            VStack(spacing: 8) {
                STTSection(layout: .desktop, recentOpen: $recentOpen)
                TTSSection(desktop: true)
                desktopSpeechStatus
                modelNotice
                if DictationQueueRows.hasContent(appState) {
                    DictationQueueRows()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .sectionCard(padding: 10)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .scrollIndicators(.visible)
    }

    /// The idle cards determine the menu-bar viewport, including localized
    /// wrapping and theme metrics. Jobs never participate in outer sizing.
    /// The desktop Dashboard continues to use its independent resizable layout.
    private var compactCards: some View {
        HStack(alignment: .top, spacing: Self.columnGap) {
            TTSSection().frame(width: Self.columnWidth)
            STTSection(layout: .popoverSizing).frame(width: Self.columnWidth)
        }
        .fixedSize(horizontal: false, vertical: true)
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .overlay {
            HStack(alignment: .top, spacing: Self.columnGap) {
                TTSSection().frame(width: Self.columnWidth)
                STTSection(layout: .popover, recentOpen: $recentOpen)
                    .frame(width: Self.columnWidth)
            }
        }
    }

    private var retroConsole: some View {
        Group {
            if hostedInWindow {
                HStack(spacing: 12) {
                    signalMeter
                    engineIndicators
                }
            } else {
                VStack(spacing: 9) {
                    HStack(spacing: 8) {
                        Spacer()
                        engineIndicators
                    }
                    signalMeter
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(CRTPalette.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(CRTPalette.line).frame(height: 1) }
    }

    private var engineIndicators: some View {
        HStack(spacing: 8) {
            engineLED("WHISPER", enabled: appState.whisperLoaded)
            engineLED("KOKORO", enabled: appState.kokoroLoaded && ModelCatalog.kokoroAvailable())
        }
        .fixedSize()
    }

    private var signalMeter: some View {
        HStack(spacing: 10) {
            ConsoleSignalLabel(state: signal)
                .frame(width: 112, alignment: .leading)
            // Lit only while recording: the meter shows the microphone.
            ThemedMeter(value: Double(Self.meterLevel(signal: signal, micLevel: appState.micLevel)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(signal.accessibilityLabel))
    }

    /// An engine's availability: on = good, off = off (status tones, never the accent).
    private func engineLED(_ label: LocalizedStringKey, enabled: Bool) -> some View {
        HStack(spacing: 4) {
            StatusIndicator(enabled ? .good : .off)
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(enabled ? CRTPalette.muted : CRTPalette.dim)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .overlay(Rectangle().strokeBorder(CRTPalette.controlLine))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(enabled ? Text("On") : Text("Off"))
    }

    /// The console meter's value: the microphone level while recording,
    /// otherwise dark (never a leftover level from the last recording).
    static func meterLevel(signal: CRTSignalState, micLevel: Float) -> Float {
        signal == .recording ? max(0, min(1, micLevel.isFinite ? micLevel : 0)) : 0
    }

    private var signal: CRTSignalState {
        .resolve(stt: appState.sttState, playback: appState.playbackState)
    }

    @ViewBuilder private var modelNotice: some View {
        if SpeechModelWarning.isNeeded(whisperInstalled: appState.whisperModelInstalled,
                                      kokoroAvailable: ModelCatalog.kokoroAvailable()) {
            Button { appState.openDashboard(settings: true, page: .models) } label: {
                Text("Speech models missing — download in Settings")
                    .font(.caption)
                    .foregroundStyle(SpeechModelWarning.color(theme: visualTheme, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.voiceControl)
            .help("Settings")
        }
    }

    /// The speech line's "a model is installed here" (either engine).
    private var speechModelInstalledHere: Bool {
        appState.whisperModelInstalled || ModelCatalog.kokoroAvailable()
    }

    private var desktopSpeechStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let line = speechStatus.line {
                ServerSpeechLineLabel(line: line, wraps: true)
            } else {
                // Selection isn't reachability. An unprobed or unconfirmed
                // server route must not be labelled online (or offline).
                Text(verbatim: appState.serverRoute == .notSelected
                     ? L("Speech: This Mac") : L("Speech: Servers (unconfirmed)"))
                    .themedText(.caption)
            }
            if speechStatus.showsBackupUse {
                Text(verbatim: speechStatus.backupUse.text).themedText(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if showSettings {
                HeaderGlyph(theme: visualTheme)
                Text("Settings")
                    .themedText(.heading, standard: .headline)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
            } else {
                ThemedBrandHeader(brand: .app) { HeaderGlyph(theme: visualTheme) }
            }
            Spacer()
            // Owner 2026-10-09: the shared wide gear. In the menu-bar panel it
            // always opens the desktop window on Settings, never Settings here.
            TicToolsSettingsButton(selected: showSettings,
                                   help: showSettings ? String(localized: "Back") : String(localized: "Settings")) {
                if hostedInWindow {
                    appState.dashboardShowsSettings.toggle()
                } else {
                    // The panel never toggles: it always lands on Settings.
                    appState.openDashboard(settings: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .anchorPreference(key: RecentPanelAnchorKey.self, value: .bounds) { [.ceiling: $0] }
    }

    private var footer: some View {
        HStack {
            TicToolsFooterLink(String(localized: "Dashboard"), help: String(localized: "Open window")) { appState.openDashboard() }
            Spacer()
            // Speech servers (#55): only while the speech servers are chosen and something is
            // known, so the footer is unchanged otherwise.
            if let line = speechStatus.line {
                ServerSpeechLineLabel(line: line)
                Spacer()
            }
            TicToolsFooterLink(String(localized: "Quit")) { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// "Speech: server" / "Speech: This Mac (backup)" / "Speech: Offline", in the
/// footer links' caption size so the footer keeps its height.
struct ServerSpeechLineLabel: View {
    let line: ServerSpeechLine
    var wraps = false

    var body: some View {
        HStack(spacing: 5) {
            StatusIndicator(Self.tone(line))
            Text(verbatim: line.title)
                .themedText(.caption)
                .lineLimit(wraps ? nil : 1)
        }
        .fixedSize(horizontal: !wraps, vertical: true)
        .accessibilityElement(children: .combine)
    }

    static func tone(_ line: ServerSpeechLine) -> StatusTone {
        switch line {
        case .server: return .good
        case .thisMacBackup: return .warning
        case .offline: return .problem
        }
    }
}

/// Voice Hub's model notice, deliberately orange rather than the red app accent.
/// Opaque colours preserve small-text contrast on CRT and native panel backgrounds.
enum SpeechModelWarning {
    static func isNeeded(whisperInstalled: Bool, kokoroAvailable: Bool) -> Bool {
        !whisperInstalled || !kokoroAvailable
    }

    static func color(theme: VisualTheme, scheme: ColorScheme) -> Color {
        let hex = theme == .retro || scheme == .dark ? 0xFFAD42 : 0x9B4800
        return Color(.sRGB, red: Double((hex >> 16) & 255) / 255,
                     green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, opacity: 1)
    }
}

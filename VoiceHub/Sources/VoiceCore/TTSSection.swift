import SwiftUI
import TicToolsTheme

struct TTSSection: View {
    @EnvironmentObject var appState: VoiceAppState
    var desktop = false
    /// Bumped by Clear to recreate the TextField: NSTextField's field editor
    /// keeps its horizontal scroll after long text is cleared, drawing the
    /// placeholder scrolled ("…ste text…"). A fresh identity resets it.
    @State private var fieldResetToken = 0
    @Environment(\.visualTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: desktop ? 7 : 10) {
            HStack {
                Label("Text to Speech", systemImage: "speaker.wave.2.fill")
                    .themedText(.heading, standard: .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                statusBadge
            }

            // Not installed on this Mac (`.notInstalled`): the popover's model
            // notice says so once, so no line here.
            if appState.readAloudBlock == .engineOff {
                StatusLine(.warning, "\(appState.ttsEngine.rawValue) is off — enable it in Settings → Models")
                    .font(.caption)
            }
            if appState.readAloudBlock == .serverUnavailable {
                StatusLine(.warning, verbatim: ServerEntryGates.readAloudUnavailableNotice(engine: appState.ttsEngine))
                    .font(.caption)
            }

            // Compact text input: a one-line field you paste into (shows the
            // start of the text), with a matching Clear button on the same row.
            HStack(spacing: 8) {
                TextField("Type or paste text…", text: $appState.ttsText,
                          prompt: theme == .retro
                            ? Text("Type or paste text…").foregroundColor(CRTPalette.dim) : nil)
                    .id(fieldResetToken)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textFieldStyle(.themed)
                    .controlSize(.large)

                if !appState.ttsText.isEmpty {
                    Button("Clear") {
                        appState.ttsText = ""
                        fieldResetToken += 1
                    }
                    .pillButton()
                }
            }

            if appState.ttsText.isEmpty {
                Text("Leave empty to speak selected text from any app")
                    .themedText(.caption)
            }

            // Playback controls — matching pill style.
            HStack(spacing: 8) {
                Button(action: { appState.speakSelectedText() }) {
                    Label(
                        appState.ttsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Speak Selection" : "Speak",
                        systemImage: "play.fill"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .pillButtonProminent()
                // One gate for every case (engine off, not installed, server
                // unavailable with no backup): `VoiceAppState.readAloudBlock`.
                .disabled(appState.readAloudBlock != nil)

                Button(action: { appState.pauseResume() }) {
                    Image(systemName: appState.playbackState == .paused ? "play.fill" : "pause.fill")
                        .padding(.vertical, 4)
                }
                .pillButton()
                .disabled(
                    appState.playbackState == .idle
                        || appState.playbackState == .generating
                )

                Button(action: { appState.stopSpeech() }) {
                    Image(systemName: "stop.fill")
                        .padding(.vertical, 4)
                }
                .pillButton()
                .disabled(appState.playbackState == .idle)
            }

            if !appState.ttsNotice.isEmpty {
                StatusLine(.warning, verbatim: appState.ttsNotice)
                    .font(.caption2)
                if let permission = appState.selectionCapturePermission {
                    Button(action: { NSWorkspace.shared.open(permission.settingsURL) }) {
                        Text(verbatim: permission.settingsButtonTitle)
                    }
                    .pillButton()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sectionCard(padding: desktop ? 10 : 14)
    }

    /// Playback status, in the semantic tones: generating = pending,
    /// playing = good, paused = pending.
    @ViewBuilder
    private var statusBadge: some View {
        switch appState.playbackState {
        case .idle:
            EmptyView()
        case .generating:
            HStack(spacing: 4) {
                WorkingIndicator()
                Text("Generating").font(.caption2).foregroundStyle(.secondary)
            }
        case .playing:
            StatusLine(.good, "Playing").font(.caption2)
        case .paused:
            StatusLine(.warning, "Paused").font(.caption2)
        }
    }
}

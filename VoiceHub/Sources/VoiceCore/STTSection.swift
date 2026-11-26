import SwiftUI
import TicToolsTheme

struct STTSection: View {
    enum Layout { case desktop, popover, popoverSizing }

    @EnvironmentObject var appState: VoiceAppState
    @Environment(\.visualTheme) private var theme
    /// Retro's Recent panel; VoicePopover draws it (see RecentTranscriptsPanel).
    @Binding var recentOpen: Bool
    let layout: Layout
    private var showsQueue: Bool { layout != .popoverSizing }
    private var compactQueue: Bool { layout == .popover }
    private var isRecording: Bool { appState.sttState == .recording && showsQueue }

    init(layout: Layout, recentOpen: Binding<Bool> = .constant(false)) {
        _recentOpen = recentOpen
        self.layout = layout
    }

    /// Localized "2 min ago"-style label for a history entry, recomputed each
    /// time the Recent menu opens (RelativeDateTimeFormatter follows the locale,
    /// so it reads correctly in French too).
    private static let relFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
    static func relativeTime(_ date: Date) -> String {
        relFormatter.localizedString(for: date, relativeTo: Date())
    }
    private func relativeTime(_ date: Date) -> String { Self.relativeTime(date) }

    var body: some View {
        let showsInlineQueue = compactQueue && DictationQueueRows.hasContent(appState)
        VStack(alignment: .leading, spacing: layout == .desktop ? 7 : (showsInlineQueue ? 6 : 10)) {
            HStack {
                Label("Speech to Text", systemImage: "mic.fill")
                    .themedText(.heading, standard: .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if layout == .desktop {
                    ZStack(alignment: .trailing) {
                        RecordingBadge().font(.caption2).hidden().accessibilityHidden(true)
                        sttBadge
                    }
                }
            }

            // Primary action. The mic is single: while recording, the button
            // stops & enqueues; otherwise it starts a NEW recording — even while
            // prior jobs are still transcribing in the background. A small,
            // separated discard sits beside it while recording.
            HStack(spacing: 8) {
                Button(action: { appState.toggleDictation() }) {
                    Group {
                        if isRecording {
                            Label("Stop & Transcribe", systemImage: "stop.circle.fill")
                        } else {
                            Label("Dictate", systemImage: "mic.badge.plus")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                // Recording is a status (problem red), not the accent: Standard's
                // fill turns the system red while it records.
                .pillButtonProminent(tint: appState.sttState == .recording ? StatusTone.problem.color : nil)
                .disabled(!appState.whisperLoaded)

                // Reserve the desktop discard slot so the primary action
                // does not resize when the mic starts or stops.
                if isRecording || layout == .desktop {
                    Button(role: .cancel, action: { appState.cancelSTT() }) {
                        Image(systemName: "xmark")
                            .padding(.vertical, 4)
                    }
                    .pillButton()
                    .help("Discard this recording")
                    .opacity(isRecording ? 1 : 0)
                    .allowsHitTesting(isRecording)
                    .disabled(!isRecording)
                    .accessibilityHidden(!isRecording)
                }
            }

            // Preserve the popover's independent fixed-height viewport. On
            // desktop the same rows live below both control cards instead.
            if showsInlineQueue {
                ScrollView {
                    DictationQueueRows()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .scrollIndicators(.visible)
                .frame(maxHeight: .infinity)
                .padding(.top, 2)
            }

            // Copy Last (the newest transcript) sits beside a Recent menu that
            // lists the last 20 transcripts with a relative time + preview.
            HStack(spacing: 8) {
                Button(action: { appState.copyLastTranscription() }) {
                    Label(
                        appState.transcriptionCopied ? "Copied" : "Copy Last",
                        systemImage: appState.transcriptionCopied ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .pillButton()
                .disabled(!appState.canCopyLastTranscription)
                .help("Copy last transcription to clipboard")

                // Standard: the native pull-down. Retro: the kit's CRT button
                // opening Voice Hub's CRT list (RecentTranscriptsPanel), not the
                // system menu, which looked out of place in Retro.
                // The native Menu remains a sizing child in Retro. Anchor its
                // replacement to the same trailing edge, not the centre of the
                // native menu's potentially wider frame. Standard is unchanged.
                ZStack(alignment: .trailing) {
                    Menu {
                        ForEach(appState.recentTranscripts) { entry in
                            Button {
                                appState.copyTranscript(entry)
                            } label: {
                                let time = relativeTime(entry.date)
                                let caption = layout == .desktop ? entry.caption(time: time) : time
                                Text("\(caption)  ·  \(entry.preview)")
                            }
                        }
                    } label: {
                        Label("Recent", systemImage: "clock.arrow.circlepath")
                            .padding(.vertical, 4)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.bordered)
                    .opacity(theme.isRetro ? 0 : 1)
                    .allowsHitTesting(!theme.isRetro)
                    .accessibilityHidden(theme.isRetro)
                    if theme.isRetro {
                        Button { recentOpen.toggle() } label: {
                            HStack(spacing: 6) {
                                Label("Recent", systemImage: "clock.arrow.circlepath")
                                Image(systemName: recentOpen ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.bold))
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.voiceControl)
                        .onKeyPress(.downArrow) {
                            if !recentOpen { recentOpen = true }
                            return .handled
                        }
                        .anchorPreference(key: RecentPanelAnchorKey.self, value: .bounds) { recentOpen ? [.button: $0] : [:] }
                    }
                }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .disabled(appState.recentTranscripts.isEmpty)
                .help("Copy an earlier transcription")
            }
            // Keep localized recovery labels at their natural height; only
            // the queue may compress when the compact viewport is occupied.
            .fixedSize(horizontal: false, vertical: true)

            if !showsInlineQueue {
                if appState.whisperLoaded {
                    Text(appState.whisperStatusSubtitle)
                        .themedText(.caption)
                } else if appState.whisperModelInstalled {
                    // No model at all: the popover's orange notice says so once.
                    Text("Whisper is off — enable it in Settings → Models")
                        .themedText(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sectionCard(padding: layout == .desktop ? 10 : 14)
    }

    /// Dictation status, in the semantic tones: recording = problem red with
    /// the REC dot (never the kit's cross), queued work = pending.
    @ViewBuilder
    private var sttBadge: some View {
        switch appState.sttState {
        case .idle:
            EmptyView()
        case .recording:
            RecordingBadge().font(.caption2)
        case .transcribing:
            HStack(spacing: 4) {
                WorkingIndicator()
                Text("\(appState.activeJobCount) in queue").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// The same actions and complete recovery text on both surfaces. The host,
/// not the rows, decides which scroll view owns their height.
struct DictationQueueRows: View {
    @EnvironmentObject var appState: VoiceAppState

    static func hasContent(_ appState: VoiceAppState) -> Bool {
        !appState.dictationJobs.isEmpty || !appState.sttNotice.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(appState.dictationJobs) { job in jobRow(job) }
            if !appState.sttNotice.isEmpty {
                StatusLine(.warning, verbatim: appState.sttNotice).font(.caption2)
            }
        }
    }

    @ViewBuilder
    private func jobRow(_ job: DictationJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
            switch job.state {
            case .queued:
                StatusIndicator(.off)
                Text("Queued · \(job.displayTarget)").foregroundStyle(.secondary)
            case .transcribing:
                WorkingIndicator()
                Text("Transcribing · \(job.displayTarget)").foregroundStyle(.secondary)
            case .ready where job.needsManualInsert:
                StatusLine(.warning, "Ready to insert · \(job.displayTarget)")
            case .ready:
                StatusIndicator(.good)
                Text("Ready · \(job.displayTarget)").foregroundStyle(.secondary)
            case .delivered:
                StatusIndicator(.good)
                Text("Delivered · \(job.displayTarget)").foregroundStyle(.secondary)
            case .failed:
                StatusLine(.warning, verbatim: job.error ?? L("Failed"))
            case .cancelled:
                StatusIndicator(.off)
                Text("Cancelled").foregroundStyle(.secondary)
            }
            Spacer()
            if job.needsManualInsert {
                Button("Insert") { appState.insertNow(job.id) }
                    .buttonStyle(.voiceControl)
                    .controlSize(.small)
                    .help("Insert this transcript into the current app")
            }
            if job.state == .failed && appState.canRetryJob(job.id) {
                Button("Retry") { appState.retryJob(job.id) }
                    .buttonStyle(.voiceControl)
                    .controlSize(.small)
            }
            if job.state.isActive || job.needsManualInsert || job.state == .failed {
                Button(action: { appState.cancelJob(job.id) }) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.voiceControl)
                .controlSize(.small)
                .help(job.state == .failed || job.needsManualInsert
                    ? "Discard this recording"
                    : "Cancel this transcription")
            }
            }
            if job.needsManualInsert {
                if let reason = job.error, !reason.isEmpty {
                    Text(verbatim: reason).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let transcript = job.transcript {
                    Text(verbatim: transcript)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.caption2)
    }
}

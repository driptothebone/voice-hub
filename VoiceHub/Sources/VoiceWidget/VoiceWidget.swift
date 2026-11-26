import WidgetKit
import SwiftUI
import AppIntents

/// Interactive Voice Hub widget. Reads dictation status from the App Group
/// (written by the app via VoiceWidgetBridge) and shows a Dictate button whose
/// tap writes a command the app picks up — so you can start/stop dictation from
/// the widget without bringing the app forward.

// MARK: - Interactive button

struct ToggleDictationIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Dictation"
    static var description = IntentDescription("Start or stop Voice Hub dictation.")

    func perform() async throws -> some IntentResult {
        VoiceWidgetBridge.requestToggleDictation()
        // Nudge the widget to re-read once the app has had a moment to react.
        VoiceWidgetBridge.reloadWidget()
        return .result()
    }
}

// MARK: - Timeline

struct VoiceEntry: TimelineEntry {
    let date: Date
    let status: String
    let lastText: String
}

struct VoiceProvider: TimelineProvider {
    private func currentEntry() -> VoiceEntry {
        let s = VoiceWidgetBridge.readStatus()
        return VoiceEntry(date: .distantPast, status: s.status, lastText: s.lastText)
    }

    func placeholder(in context: Context) -> VoiceEntry {
        VoiceEntry(date: .distantPast, status: "idle", lastText: "")
    }

    func getSnapshot(in context: Context, completion: @escaping (VoiceEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VoiceEntry>) -> Void) {
        // Static: the app reloads this widget on every status change, so no
        // scheduled refresh is needed.
        completion(Timeline(entries: [currentEntry()], policy: .never))
    }
}

// MARK: - View

struct VoiceWidgetEntryView: View {
    var entry: VoiceEntry

    private var isRecording: Bool { entry.status == "recording" }
    private var isTranscribing: Bool { entry.status == "transcribing" }

    private var statusLabel: String {
        switch entry.status {
        case "recording": return "Recording"
        case "transcribing": return "Transcribing…"
        default: return "Ready"
        }
    }

    private var statusColor: Color {
        switch entry.status {
        case "recording": return .red
        case "transcribing": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.tint)
                Text("Voice Hub")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            HStack(spacing: 5) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                Spacer()
            }

            if !entry.lastText.isEmpty {
                Text(entry.lastText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)

            Button(intent: ToggleDictationIntent()) {
                Label(isRecording ? "Stop" : "Dictate",
                      systemImage: isRecording ? "stop.fill" : "mic.fill")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(isRecording ? .red : .accentColor)
            .disabled(isTranscribing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Widget

@main
struct VoiceWidget: Widget {
    let kind = "VoiceWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: VoiceProvider()) { entry in
            VoiceWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Voice Hub")
        .description("Dictation status and a one-tap Dictate button.")
        .supportedFamilies([.systemSmall])
    }
}

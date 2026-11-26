import SwiftUI
import TicToolsTheme

/// Visualizer's dashboard dimensions and Settings directory width.
enum DashboardLayout {
    static let defaultSize = CGSize(width: 520, height: 500)
    static let minimumSize = CGSize(width: 520, height: 400)
    static let sidebarWidth: CGFloat = 166
}

enum VoiceSettingsPage: String, CaseIterable, Identifiable {
    // Owner 2026-10-09 suite order: Appearance, everyday pages (the voice
    // first), rarely-opened setup, Agents, About.
    case display, textToSpeech, speechToText, models, localAPI, agents, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .display: "Appearance"
        case .speechToText: "Speech to text"
        case .textToSpeech: "Text to speech"
        case .models: "Models"
        case .localAPI: "Local API"
        case .agents: "Agents"
        case .about: "About"
        }
    }
    var icon: String {
        switch self {
        case .display: "rectangle.3.group"
        case .speechToText: "mic"
        case .textToSpeech: "speaker.wave.2"
        case .models: "shippingbox"
        case .localAPI: "network"
        case .agents: "terminal"
        case .about: "info.circle"
        }
    }
    var macros: [MacroAction] {
        switch self {
        case .speechToText: [.toggleDictation]
        case .textToSpeech: [.readSelection, .pauseResume, .stopSpeech]
        default: []
        }
    }
}

/// Same small square gear as Visualizer's panel; the active Settings state
/// stays red even if the optional custom accent is changed.
/// App-owned backing keeps the released theme kit byte-for-byte intact.
/// CRT buttons on the glass have an opaque control floor behind kit chrome.
struct VoiceControlStyle: PrimitiveButtonStyle {
    // CRTPalette.panel is translucent (72%); using it as a backing still
    // leaks the root grid. Keep the same hue with a genuinely opaque floor.
    static let retroBackground = Color(red: 12 / 255, green: 10 / 255, blue: 20 / 255)
    @Environment(\.visualTheme) private var theme
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        ThemedButtonStyle(prominent: prominent).makeBody(configuration: configuration)
            .background(theme.isRetro ? Self.retroBackground : .clear)
    }
}
extension PrimitiveButtonStyle where Self == VoiceControlStyle {
    static var voiceControl: VoiceControlStyle { VoiceControlStyle() }
    static var voiceControlProminent: VoiceControlStyle { VoiceControlStyle(prominent: true) }
}

/// Reference-width directory, with wrapped titles rather than clipping EN/FR.
struct SettingsDirectoryRow: View {
    let page: VoiceSettingsPage
    let selected: Bool
    @Environment(\.visualTheme) private var theme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: page.icon).frame(width: 18)
            Text(LocalizedStringKey(page.title))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(selected && !theme.isRetro ? Color.white : Color.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: theme.isRetro ? 0 : 6)
                .fill(selected ? Color.red.opacity(theme.isRetro ? 0.16 : 1) : .clear)
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.red).frame(width: 2).opacity(theme.isRetro && selected ? 1 : 0)
        }
        .contentShape(Rectangle())
    }
}


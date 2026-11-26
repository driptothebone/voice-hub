import Foundation

/// A Piper voice as the picker shows it, parsed from its file name.
///
/// Piper voices are named `<language>_<REGION>-<dataset>-<quality>` (for
/// example `en_US-ljspeech-high`). The picker used to list that raw id with a
/// guessed language, so a single installed voice read as one cryptic option.
/// The id stays the stored selection and the synthesis argument; only the
/// label changes.
struct PiperVoice: Identifiable, Equatable {
    let id: String
    /// Locale code as Piper writes it, e.g. `en_US`.
    let localeCode: String
    /// Dataset/speaker name, e.g. `LJSpeech`.
    let name: String
    /// Piper's quality tag (`x_low`, `low`, `medium`, `high`), if present.
    let quality: String?

    /// Known dataset spellings; anything else is capitalised.
    private static let names = ["ljspeech": "LJSpeech", "libritts": "LibriTTS", "libritts_r": "LibriTTS-R"]

    init(id: String) {
        self.id = id
        let parts = id.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        let qualities: Set<String> = ["x_low", "low", "medium", "high"]
        if parts.count >= 3, qualities.contains(parts[parts.count - 1]) {
            localeCode = parts[0]
            quality = parts[parts.count - 1]
            let dataset = parts[1..<(parts.count - 1)].joined(separator: "-")
            name = Self.names[dataset.lowercased()] ?? dataset.prefix(1).uppercased() + dataset.dropFirst()
        } else if parts.count == 2 {
            localeCode = parts[0]
            quality = nil
            name = Self.names[parts[1].lowercased()] ?? parts[1].prefix(1).uppercased() + parts[1].dropFirst()
        } else {
            localeCode = ""
            quality = nil
            name = id
        }
    }

    /// "LJSpeech (high)".
    var displayName: String { quality.map { "\(name) (\($0.replacingOccurrences(of: "_", with: " ")))" } ?? name }

    /// BCP-47 style, for the footer next to the id (`en-US`).
    var locale: String { localeCode.replacingOccurrences(of: "_", with: "-") }

    /// Picker section, in the app's language: "English (United States)".
    func group(language: String = Bundle.main.preferredLocalizations.first ?? "en") -> String {
        guard !localeCode.isEmpty else { return L("Other") }
        return Locale(identifier: language).localizedString(forIdentifier: localeCode) ?? localeCode
    }

    /// Installed voices grouped by language, groups and voices sorted.
    static func groups(_ ids: [String],
                       language: String = Bundle.main.preferredLocalizations.first ?? "en")
        -> [(name: String, voices: [PiperVoice])] {
        let voices = ids.map(PiperVoice.init(id:))
        let byGroup = Dictionary(grouping: voices) { $0.group(language: language) }
        return byGroup.keys.sorted().map { key in
            (name: key, voices: (byGroup[key] ?? []).sorted { $0.displayName < $1.displayName })
        }
    }
}

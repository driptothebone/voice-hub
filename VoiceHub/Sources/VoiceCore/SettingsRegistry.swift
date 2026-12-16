import Foundation
import VoiceHubControl
#if !os(Linux)
import TicToolsTheme
#endif

/// Every Settings value with its type, allowed values and description, for
/// `voice-hub settings list/get/set` (spec §5). An agent can learn the whole
/// app from `settings list --json` without reading the docs.
///
/// The registry only parses and validates; the values themselves live where
/// the Settings pane keeps them, reached through `SettingsBackend` (the live
/// `VoiceAppState`, on the main thread). Tests drive it with a fake backend.
/// Setters are idempotent: setting the current value changes nothing and
/// reports `changed: false`.
///
/// On Linux (the headless voice-hub-server) only the settings that change
/// what the server does exist: `stt.model`, `stt.language`, `engines.*` and
/// `network.*`. Read-aloud, dictation, shortcuts, audio devices and the
/// interface have no meaning without the macOS app and are compiled out.

// MARK: - Backend

/// What the registry reads and changes. `VoiceAppState` conforms (main thread
/// only); most requirements are its existing Settings properties.
protocol SettingsBackend: AnyObject {
    #if !os(Linux)
    // Text to Speech
    var ttsEngine: TTSEngine { get }
    var availableTTSEngines: [TTSEngine] { get }
    var ttsVoice: String { get }
    var ttsSpeed: Double { get set }
    /// Switch engines the way the Settings picker does, keeping a valid voice.
    func settingsSelectEngine(_ engine: TTSEngine)
    /// The voices `engine` can speak with, as Voice Hub stores the selection.
    func settingsVoices(for engine: TTSEngine) -> [String]
    func settingsDefaultVoice(for engine: TTSEngine) -> String
    func settingsLookupVoice(_ raw: String, engine: TTSEngine) -> ReadAloudVoiceLookup
    func setVoice(_ name: String)
    #endif

    // Speech to Text
    var sttModel: STTModel { get }
    var availableSTTModels: [STTModel] { get }
    var sttState: STTState { get }
    func selectSTTModel(_ raw: String) throws
    var sttLanguage: String { get }
    func setSTTLanguage(_ language: String)
    #if !os(Linux)
    var dictationChimeEnabled: Bool { get set }
    var verifyBeforeInsert: Bool { get set }
    var autoCopyTranscripts: Bool { get set }

    // Macros
    var macroBindings: MacroBindings { get }
    var macroRegistration: [MacroSlot: MacroRegistration] { get }
    /// Assign or clear a slot. A refusal (a special key whose mapping did not
    /// land, #6) leaves the slot as it was.
    @discardableResult
    func setMacroShortcut(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage?
    /// Why `shortcut` cannot go into `slot` (a special key another slot holds
    /// or that cannot be mapped, #6), or nil.
    func macroShortcutRefusal(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage?
    /// Special keys taken out of a slot whose mapping a keyboard kept, with
    /// that slot (#19): the slot's `warning` says so.
    var specialKeysLeftMapped: [SpecialKey: MacroSlot] { get }

    // Audio devices
    var inputDeviceUID: String { get set }
    var outputDeviceUID: String { get set }
    func settingsDevices(input: Bool) -> [Services.AudioDeviceOption]
    func settingsDefaultDeviceUID(input: Bool) -> String?

    // Interface
    var settingsVisualTheme: VisualTheme { get set }
    var settingsColouredMenuBarIcon: Bool { get set }
    var settingsAccentChoice: AccentChoice { get set }
    var settingsCRTSweep: Bool { get set }
    var showInDock: Bool { get set }
    var showInMenuBar: Bool { get set }
    var appLanguage: String { get set }
    #endif

    // Models
    /// The saved Whisper switch (not whether a model is installed).
    var whisperDesired: Bool { get }
    var kokoroLoaded: Bool { get }
    var piperLoaded: Bool { get }
    var whisperModelInstalled: Bool { get }
    /// A recording or queued/transcribing dictation that Whisper off would discard.
    var hasCancellableDictation: Bool { get }
    /// Kokoro's model, voices and runtime are present (the engine picker's test).
    var settingsKokoroInstalled: Bool { get }
    var piperAvailable: Bool { get }
    func setModelEnabled(whisper: Bool?, kokoro: Bool?, piper: Bool?)

    // Local API server
    var serverEnabled: Bool { get }
    func setServerEnabled(_ on: Bool)
    var serverBindScope: ServerBindScope { get set }
    var serverPort: Int { get set }
    var requireLocalKey: Bool { get set }

    #if !os(Linux)
    // Speech servers (non-secret values only; tokens are never reachable here)
    /// The saved engine choice and server list, from the same store the Models pane uses.
    var speechServerSettings: SpeechServerSettings { get }
    /// Saves the engine choice, and only it, through the list's one owner
    /// (`SpeechServerWriter`, #103): the list is never written back from a copy.
    func saveSpeechServerLocation(_ location: SpeechEngineLocation) throws
    #endif
}

// MARK: - Read-aloud voices

/// A voice the user named explicitly, resolved for one engine.
struct ResolvedReadAloudVoice: Equatable {
    /// The selection as Voice Hub stores it (Kokoro friendly name, Piper id).
    let stored: String
    /// What the synthesizer takes (Kokoro raw archive id, Piper id).
    let synthesis: String
}

enum ReadAloudVoiceLookup: Equatable {
    case found(ResolvedReadAloudVoice)
    /// A real voice this build will not speak.
    case unavailable(reason: String)
    case unknown
}

/// Strict resolution of an explicitly requested voice: it resolves to itself
/// or fails. Never another voice, never the default.
enum ReadAloudVoices {
    static func lookup(_ raw: String, engine: TTSEngine,
                       kokoro: (String) -> KokoroVoiceCatalog.Resolution = { KokoroVoiceCatalog.resolve($0) },
                       piperVoices: [String]) -> ReadAloudVoiceLookup {
        let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return .unknown }
        switch engine {
        case .kokoro:
            switch kokoro(wanted) {
            case .resolved(let voice): return .found(ResolvedReadAloudVoice(stored: voice.name, synthesis: voice.id))
            case .unavailable(_, let reason): return .unavailable(reason: reason)
            case .unknown: return .unknown
            }
        case .piper:
            guard let id = piperVoices.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                return .unknown
            }
            return .found(ResolvedReadAloudVoice(stored: id, synthesis: id))
        }
    }
}

// MARK: - Definitions

enum SettingType: String {
    case bool, int, number, string
    case enumeration = "enum"
    case shortcut, device
}

/// When a change takes effect.
enum SettingApplies: String {
    case live, relaunch
}

/// One setting: what it is, where it lives in Settings, and how to read,
/// validate and change it.
struct SettingDefinition {
    let key: String
    let type: SettingType
    /// The label in Settings.
    let title: String
    let description: String
    /// The Settings section, e.g. "Text to Speech".
    let section: String
    var applies: SettingApplies = .live
    var minimum: Double?
    var maximum: Double?
    var step: Double?
    let defaultValue: (SettingsBackend) -> JSONValue
    /// Allowed values right now (nil when free-form within the type).
    var allowed: (SettingsBackend) -> [JSONValue]? = { _ in nil }
    let read: (SettingsBackend) -> JSONValue
    /// Extra read-only fields for this setting's info (display name, status).
    var extras: (SettingsBackend) -> [String: JSONValue] = { _ in [:] }
    /// Parses `value` and applies it when it differs from the current value.
    /// Returns whether anything changed. Throws `ControlError`.
    let write: (SettingsBackend, JSONValue) throws -> Bool
}

struct SettingsRegistry {
    let backend: SettingsBackend

    static var keys: [String] { definitions.map(\.key) }

    static func definition(_ key: String) -> SettingDefinition? {
        let wanted = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return definitions.first { $0.key == wanted }
    }

    /// `settings.list` result.
    func list() -> JSONValue {
        ["settings": .array(Self.definitions.map(info))]
    }

    /// SettingInfo for `key`; unknown keys throw `not_found` listing every key.
    func get(_ key: String) throws -> JSONValue {
        info(try Self.require(key))
    }

    /// `settings.set` result: `{"setting": SettingInfo, "changed": Bool}`.
    func set(_ key: String, to value: JSONValue) throws -> JSONValue {
        let definition = try Self.require(key)
        let changed = try definition.write(backend, value)
        return ["setting": info(definition), "changed": .bool(changed)]
    }

    func info(_ definition: SettingDefinition) -> JSONValue {
        var object: [String: JSONValue] = [
            "key": .string(definition.key),
            "value": definition.read(backend),
            "type": .string(definition.type.rawValue),
            "title": .string(definition.title),
            "description": .string(definition.description),
            "allowed": definition.allowed(backend).map(JSONValue.array) ?? .null,
            "min": definition.minimum.map(JSONValue.number) ?? .null,
            "max": definition.maximum.map(JSONValue.number) ?? .null,
            "step": definition.step.map(JSONValue.number) ?? .null,
            "default": definition.defaultValue(backend),
            "applies": .string(definition.applies.rawValue),
            "section": .string(definition.section),
        ]
        object.merge(definition.extras(backend)) { _, extra in extra }
        return .object(object)
    }

    private static func require(_ key: String) throws -> SettingDefinition {
        guard let definition = definition(key) else {
            throw ControlError(.notFound, "There is no setting called \(key).",
                               hint: "List them with: voice-hub settings list",
                               details: ["available": .array(keys.map(JSONValue.string))])
        }
        return definition
    }

    // MARK: The table (spec §5; key names are frozen)

    #if os(Linux)
    static let definitions: [SettingDefinition] = speechToText + engines + network
    #else
    static let definitions: [SettingDefinition] = textToSpeech + speechToText + dictation + shortcuts
        + audioDevices + interface + engines + network + speechServers
    #endif

    #if !os(Linux)
    private static let textToSpeech: [SettingDefinition] = [
        choice("tts.engine", title: "Engine", section: "Text to Speech",
               description: "Settings → Text to Speech → Engine. Which voice engine reads text aloud. Piper is listed only when it is installed. Voice Hub starts with Kokoro after a restart.",
               default: TTSEngine.kokoro.wireName,
               options: { $0.availableTTSEngines.map(\.wireName) },
               get: { $0.ttsEngine.wireName },
               set: { backend, name in
                   guard let engine = TTSEngine.allCases.first(where: { $0.wireName == name }) else { return }
                   backend.settingsSelectEngine(engine)
               }),
        SettingDefinition(
            key: "tts.voice", type: .string, title: "Voice",
            description: "Settings → Text to Speech → Voice. The voice of the current engine, by name (Kokoro, e.g. Emma) or voice id (Piper, e.g. en_US-ljspeech-high). Names must match exactly; there is no fallback to another voice.",
            section: "Text to Speech",
            defaultValue: { .string($0.settingsDefaultVoice(for: $0.ttsEngine)) },
            allowed: { backend in backend.settingsVoices(for: backend.ttsEngine).map(JSONValue.string) },
            read: { .string($0.ttsVoice) },
            write: { backend, value in
                let key = "tts.voice"
                let engine = backend.ttsEngine
                let voices = backend.settingsVoices(for: engine).map(JSONValue.string)
                guard let text = SettingValue.text(value), !text.isEmpty else {
                    throw invalid(key, value, "Name a voice of \(engine.rawValue).", allowed: voices)
                }
                switch backend.settingsLookupVoice(text, engine: engine) {
                case .found(let voice):
                    guard voice.stored != backend.ttsVoice else { return false }
                    backend.setVoice(voice.stored)
                    return true
                case .unavailable(let reason):
                    throw invalid(key, value, "That voice is not available in this build: \(reason)", allowed: voices)
                case .unknown:
                    throw invalid(key, value, "\(engine.rawValue) has no voice with that name. Allowed: \(joined(voices)).",
                                  allowed: voices)
                }
            }),
        SettingDefinition(
            key: "tts.speed", type: .number, title: "Speed",
            description: "Settings → Text to Speech → Speed. How fast Voice Hub reads aloud: Speak, Speak Selection, the read-selection shortcut and voice previews. 1.0 is normal speed; values are rounded to the nearest 0.05. The local API always uses normal speed.",
            section: "Text to Speech",
            minimum: TTSSpeed.minimum, maximum: TTSSpeed.maximum, step: TTSSpeed.step,
            defaultValue: { _ in .number(TTSSpeed.normal) },
            read: { .number(TTSSpeed.snapped($0.ttsSpeed)) },
            write: { backend, value in
                guard let number = SettingValue.number(value),
                      number >= TTSSpeed.minimum - 0.0001, number <= TTSSpeed.maximum + 0.0001 else {
                    throw invalid("tts.speed", value, "Use a number from 0.5 to 2.0, for example 1.25.",
                                  details: ["min": .number(TTSSpeed.minimum), "max": .number(TTSSpeed.maximum)])
                }
                let speed = TTSSpeed.snapped(number)
                guard abs(speed - backend.ttsSpeed) > 0.0001 else { return false }
                backend.ttsSpeed = speed
                return true
            }),
    ]
    #endif

    private static let speechToText: [SettingDefinition] = [
        choice("stt.model", title: "Model", section: "Speech to Text",
               description: "Settings → Speech to Text → Model. The Whisper model used for dictation and transcription: large-v3 (the default, always allowed) or another model that is downloaded, such as large-v3-turbo.",
               default: STTModel.largeV3.rawValue,
               options: { backend in
                   let installed = backend.availableSTTModels.map(\.rawValue)
                   return [STTModel.largeV3.rawValue] + installed.filter { $0 != STTModel.largeV3.rawValue }
               },
               get: { $0.sttModel.rawValue },
               hint: "See which models are downloaded with: voice-hub models list",
               set: { backend, model in
                   try requireIdleDictation(backend)
                   do { try backend.selectSTTModel(model) } catch let error as ControlError {
                       throw error
                   } catch {
                       throw ControlError(.failed, error.localizedDescription)
                   }
               }),
        choice("stt.language", title: "Dictation language", section: "Speech to Text",
               description: "Settings → Speech to Text → Dictation language: auto (Auto-detect), en (English), fr (French) or es (Spanish).",
               default: DictationLanguages.defaultCode,
               options: { _ in DictationLanguages.codes },
               get: { $0.sttLanguage },
               set: { backend, code in
                   try requireIdleDictation(backend)
                   backend.setSTTLanguage(code)
               }),
    ]

    #if !os(Linux)
    private static let dictation: [SettingDefinition] = [
        toggle("dictation.sound", title: "Play a sound when dictation finishes", section: "Speech to Text",
               description: "Settings → Speech to Text → Play a sound when dictation finishes. A short system sound when a transcript is inserted, needs Insert, or fails.",
               default: true, get: { $0.dictationChimeEnabled }, set: { $0.dictationChimeEnabled = $1 }),
        choice("dictation.insertion_mode", title: "Verify before inserting", section: "Speech to Text",
               description: "Settings → Speech to Text → Verify before inserting. checked: insert automatically only when the app, window and text field you started in are still in front, otherwise keep the transcript for Insert. direct: always paste into the app you dictated into.",
               default: "checked",
               options: { _ in ["checked", "direct"] },
               get: { $0.verifyBeforeInsert ? "checked" : "direct" },
               set: { backend, mode in backend.verifyBeforeInsert = mode == "checked" }),
        toggle("dictation.auto_copy", title: "Also copy each transcript to the clipboard", section: "Speech to Text",
               description: "Settings → Speech to Text → Also copy each transcript to the clipboard. When on, every finished transcript is also put on the clipboard. Voice Hub never restores the previous clipboard.",
               default: false, get: { $0.autoCopyTranscripts }, set: { $0.autoCopyTranscripts = $1 }),
    ]

    /// Wire names of the Macros actions, in Settings order.
    static let shortcutActions: [(action: MacroAction, name: String)] = [
        (.toggleDictation, "dictation"), (.readSelection, "read_selection"),
        (.pauseResume, "pause_resume"), (.stopSpeech, "stop_speech"),
    ]

    private static let shortcuts: [SettingDefinition] = shortcutActions.flatMap { entry in
        (0..<MacroBindings.slotCount).map { index in
            shortcut(MacroSlot(entry.action, index), key: "shortcuts.\(entry.name).\(index + 1)")
        }
    }

    private static let audioDevices: [SettingDefinition] = [
        device("audio.microphone", input: true, title: "Microphone", automatic: "automatic",
               description: "Settings → Audio Devices → Microphone. The microphone Voice Hub records from: automatic (the Mac's current input) or a connected device by uid or exact name. Applies to Voice Hub only; the Mac's default is not changed."),
        device("audio.speaker", input: false, title: "Speaker", automatic: "system",
               description: "Settings → Audio Devices → Speaker. Where Voice Hub reads aloud: system (the Mac's default output) or a connected device by uid or exact name. Applies to Voice Hub only; the Mac's default is not changed."),
    ]

    private static let interface: [SettingDefinition] = [
        choice("interface.theme", title: "Theme", section: "Interface",
               description: "Settings → Appearance → Theme: standard or retro (Retro CRT, the default).",
               default: VisualTheme.defaultTheme.rawValue,
               options: { _ in VisualTheme.allCases.map(\.rawValue) },
               get: { $0.settingsVisualTheme.rawValue },
               set: { backend, name in
                   if let theme = VisualTheme(rawValue: name) { backend.settingsVisualTheme = theme }
               }),
        toggle("interface.coloured_menu_bar_icon", title: "Colour menu-bar icon", section: "Interface",
               description: "Settings → Appearance → Colour menu-bar icon. Draws the Retro menu-bar icon in colour. Used only with the Retro theme.",
               default: true, get: { $0.settingsColouredMenuBarIcon }, set: { $0.settingsColouredMenuBarIcon = $1 }),
        choice("interface.accent_colour", title: "Accent colour", section: "Interface",
               description: "Settings → Appearance → Accent colour: app (Voice Hub's red) or system (the accent in macOS System Settings). Tints switches, buttons and pickers in the Standard theme; Retro CRT always uses Voice Hub's red.",
               default: AccentChoice.defaultChoice.rawValue,
               options: { _ in AccentChoice.allCases.map(\.rawValue) },
               get: { $0.settingsAccentChoice.rawValue },
               set: { backend, name in
                   if let choice = AccentChoice(rawValue: name) { backend.settingsAccentChoice = choice }
               }),
        toggle("interface.crt_sweep", title: "CRT refresh sweep", section: "Interface",
               description: "Settings → Appearance → CRT refresh sweep. A slow scan band drifts down the Dock-mode window. Used only with the Retro theme, and always off while Reduce Motion is on in macOS.",
               default: ThemePreferences.sweepDefault,
               get: { $0.settingsCRTSweep }, set: { $0.settingsCRTSweep = $1 }),
        choice("interface.language", title: "App language", section: "Interface",
               description: "Settings → Interface → App language: system (follow macOS), en (English) or fr (French). Takes effect after Voice Hub relaunches.",
               applies: .relaunch,
               default: "system",
               options: { _ in ["system", "en", "fr"] },
               get: { $0.appLanguage },
               set: { backend, code in backend.appLanguage = code }),
        toggle("interface.show_in_dock", title: "Show in Dock", section: "Interface",
               description: "Settings → Appearance → Show in Dock. Shows a Dock icon independently of the menu bar and window. Both icons may be off; reopen Voice Hub or run voice-hub app open to show the window.",
               default: InterfaceSurfaces.defaults.dock, get: { $0.showInDock }, set: { $0.showInDock = $1 }),
        toggle("interface.show_in_menu_bar", title: "Show in menu bar", section: "Interface",
               description: "Settings → Appearance → Show in menu bar. Shows the menu-bar icon independently of the Dock and window. Both icons may be off; reopen Voice Hub or run voice-hub app open to show the window.",
               default: InterfaceSurfaces.defaults.menuBar, get: { $0.showInMenuBar }, set: { $0.showInMenuBar = $1 }),
    ]
    #endif

    private static let engines: [SettingDefinition] = [
        toggle("engines.whisper", title: "Whisper", section: "Models",
               description: "Settings → Models → Whisper. Speech to text: dictation and transcription. Needs a downloaded Whisper model; off also turns the dictation shortcuts off.",
               default: ModelEnabledState.defaults.whisper, get: { $0.whisperDesired },
               set: { backend, on in
                   if !on && backend.hasCancellableDictation { throw VoiceAppState.whisperOffWouldDiscardDictation }
                   if on && !backend.whisperModelInstalled {
                       throw ControlError(.unavailable, "The Whisper model is not downloaded yet, so Whisper can't be turned on.",
                                          hint: "Download it with: voice-hub models download large-v3")
                   }
                   backend.setModelEnabled(whisper: on, kokoro: nil, piper: nil)
               }),
        toggle("engines.kokoro", title: "Kokoro", section: "Models",
               description: "Settings → Models → Kokoro. Text to speech with downloaded Kokoro voices.",
               default: ModelEnabledState.defaults.kokoro, get: { $0.kokoroLoaded },
               set: { backend, on in
                   // Same rule as `models.enable kokoro`: an engine whose model
                   // is missing can't be turned on.
                   if on && !backend.settingsKokoroInstalled {
                       throw ControlError(.unavailable, "Kokoro's model files are missing, so Kokoro can't be turned on.",
                                          hint: "See which models are installed with: voice-hub models list")
                   }
                   backend.setModelEnabled(whisper: nil, kokoro: on, piper: nil)
               }),
        toggle("engines.piper", title: "Piper", section: "Models",
               description: "Settings → Models → Piper. Text to speech with Piper voices. Piper is optional and installed separately.",
               default: ModelEnabledState.defaults.piper, get: { $0.piperLoaded },
               set: { backend, on in
                   if on && !backend.piperAvailable {
                       throw ControlError(.unavailable, "Piper is not installed, so it can't be turned on.",
                                          hint: "Download it with: voice-hub models download piper; source builds also need VOICEHUB_PIPER_PYTHON.")
                   }
                   backend.setModelEnabled(whisper: nil, kokoro: nil, piper: on)
               }),
    ]

    private static let network: [SettingDefinition] = [
        toggle("network.api", title: "Enable local API", section: "Local API Server",
               description: "Settings → Local API Server → Enable local API. Serves speech to text and text to speech over HTTP, to this Mac only unless Local network or Tailscale is on.",
               default: NetworkServerStateStore.defaultEnabled, get: { $0.serverEnabled },
               set: { backend, on in backend.setServerEnabled(on) }),
        toggle("network.lan", title: "Local network (Wi-Fi/LAN)", section: "Local API Server",
               description: "Settings → Local API Server → Local network (Wi-Fi/LAN). Lets devices on your local network use the API. They need an API key; without a usable key the listener stays on this Mac.",
               default: false, get: { $0.serverBindScope.lan }, set: { $0.serverBindScope.lan = $1 }),
        toggle("network.tailscale", title: "Tailscale", section: "Local API Server",
               description: "Settings → Local API Server → Tailscale. Lets devices on your Tailscale network use the API. They need an API key; without a usable key the listener stays on this Mac.",
               default: false, get: { $0.serverBindScope.tailscale }, set: { $0.serverBindScope.tailscale = $1 }),
        SettingDefinition(
            key: "network.port", type: .int, title: "Port",
            description: "Settings → Local API Server → Port. The HTTP API's port, 1024 to 65535. A change while the API is on restarts the listener.",
            section: "Local API Server",
            minimum: 1024, maximum: 65535, step: 1,
            defaultValue: { _ in .int(Int(Paths.serverPort)) },
            read: { .int($0.serverPort) },
            write: { backend, value in
                guard let port = SettingValue.int(value), (1024...65535).contains(port) else {
                    throw invalid("network.port", value, "Use a whole number from 1024 to 65535.",
                                  details: ["min": 1024, "max": 65535])
                }
                guard port != backend.serverPort else { return false }
                backend.serverPort = port
                return true
            }),
        toggle("network.require_key_local", title: "Require a key from this Mac too", section: "Local API Server",
               description: "Settings → Local API Server → Require a key from this Mac too. When on, programs on this Mac also need an API key for the HTTP API. It keeps out other accounts and casual scripts, not software running as you. The voice-hub command never needs a key.",
               default: false, get: { $0.requireLocalKey }, set: { $0.requireLocalKey = $1 }),
    ]

    #if !os(Linux)
    /// Speech servers (issue #80): only the engine choice is a setting. The
    /// list itself (names, addresses, ports) is shown in this setting's
    /// `servers` field and edited in Settings → Models, because adding a
    /// server needs its token, which never passes through settings.
    private static let speechServers: [SettingDefinition] = {
        var engine = choice("speech.engine", title: "Speech engine", section: "Models",
                            description: "Settings → Models → Speech engine. Where speech runs: this_mac (this Mac's downloaded models, the default) or servers (the Voice Hub servers in the list, first one first, with this Mac's models as the automatic backup). Servers are added in Settings with their address and the token they issued (voice-hub --yes pair <name> on the server); tokens are never read or set here.",
                            default: SpeechEngineLocation.thisMac.rawValue,
                            options: { _ in SpeechEngineLocation.allCases.map(\.rawValue) },
                            get: { $0.speechServerSettings.location.rawValue },
                            set: { backend, name in
                                guard let location = SpeechEngineLocation(rawValue: name) else { return }
                                do { try backend.saveSpeechServerLocation(location) } catch {
                                    throw invalid(speechEngineKey, .string(name), "It could not be saved.")
                                }
                            })
        engine.extras = { backend in
            ["servers": .array(backend.speechServerSettings.servers.map { server in
                ["id": .string(server.id), "name": .string(server.displayName),
                 "host": server.host.isEmpty ? .null : .string(server.host), "port": .int(server.port)]
            })]
        }
        return [engine]
    }()

    static let speechEngineKey = "speech.engine"

    /// The choice a `speech.engine` value names, as the registry reads it
    /// (any case); nil for any other value, which the registry's own `set`
    /// refuses without writing.
    static func speechEngineLocation(_ value: JSONValue) -> SpeechEngineLocation? {
        guard let text = SettingValue.text(value) else { return nil }
        return SpeechEngineLocation.allCases.first { $0.rawValue.caseInsensitiveCompare(text) == .orderedSame }
    }

    /// The store `speech.engine` reads and writes: the Models pane's list
    /// (tests swap it for scratch preferences).
    static var serverStore: () -> SpeechServerSettingsStore = { SpeechServerSettingsStore() }

    /// The engine choice a `settings set` asks for, when it is one: the
    /// registry's own key for it (whatever the spelling, `SPEECH.ENGINE` or
    /// ` speech.engine `, as `definition` finds it) and the choice its value
    /// names. Nil for every other key, and for a value that names no choice
    /// (the registry refuses that one without writing).
    static func speechEngineChange(key: String, value: JSONValue) -> (key: String, location: SpeechEngineLocation)? {
        guard let canonical = definition(key)?.key, canonical == speechEngineKey,
              let location = speechEngineLocation(value) else { return nil }
        return (canonical, location)
    }

    /// `settings set speech.engine` (#103): the choice is written by the
    /// list's one owner, as one change of the list as it is saved then, and
    /// waited for. Off the main thread only (it traps on the main queue: the
    /// main thread never waits for the owner); the control handler calls it
    /// on a background queue. True when the choice changed; throws the
    /// registry's own refusal when the list did not take it.
    static func saveSpeechEngine(_ location: SpeechEngineLocation, value: JSONValue,
                                 store: SpeechServerSettingsStore? = nil) throws -> Bool {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let store = store ?? serverStore()
        // Off main: the control handler's background queue.
        let (before, saved) = SpeechServerWriter.owner(of: store).perform(keys: nil) { tx in
            (tx.load().location, SpeechServerEdits().setLocation(location, in: tx).saved)
        }
        guard saved else { throw invalid(speechEngineKey, value, "It could not be saved.") }
        return before != location
    }
    #endif

    // MARK: Builders

    private static func toggle(_ key: String, title: String, section: String, description: String,
                               default defaultValue: Bool,
                               get: @escaping (SettingsBackend) -> Bool,
                               set: @escaping (SettingsBackend, Bool) throws -> Void) -> SettingDefinition {
        SettingDefinition(
            key: key, type: .bool, title: title, description: description, section: section,
            defaultValue: { _ in .bool(defaultValue) },
            read: { .bool(get($0)) },
            write: { backend, value in
                guard let wanted = SettingValue.bool(value) else {
                    throw invalid(key, value, "Use on or off (also true/false, yes/no, 1/0).")
                }
                guard wanted != get(backend) else { return false }
                try set(backend, wanted)
                return true
            })
    }

    /// An enum setting. Matching is case-insensitive and exact; `set` receives
    /// the canonical option and runs only when it differs from the current one.
    private static func choice(_ key: String, title: String, section: String, description: String,
                               applies: SettingApplies = .live,
                               default defaultValue: String,
                               options: @escaping (SettingsBackend) -> [String],
                               get: @escaping (SettingsBackend) -> String,
                               hint: String? = nil,
                               set: @escaping (SettingsBackend, String) throws -> Void) -> SettingDefinition {
        SettingDefinition(
            key: key, type: .enumeration, title: title, description: description, section: section,
            applies: applies,
            defaultValue: { _ in .string(defaultValue) },
            allowed: { options($0).map(JSONValue.string) },
            read: { .string(get($0)) },
            write: { backend, value in
                let allowed = options(backend)
                guard let text = SettingValue.text(value),
                      let option = allowed.first(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) else {
                    var error = invalid(key, value, "Allowed: \(allowed.joined(separator: ", ")).",
                                        allowed: allowed.map(JSONValue.string))
                    if let hint { error.hint = hint }
                    throw error
                }
                guard option != get(backend) else { return false }
                try set(backend, option)
                return true
            })
    }

    #if !os(Linux)
    private static func shortcut(_ slot: MacroSlot, key: String) -> SettingDefinition {
        let isDefaultSlot = slot == MacroSlot(.toggleDictation, 0)
        return SettingDefinition(
            key: key, type: .shortcut,
            title: "\(slot.action.titleKey), shortcut \(slot.index + 1)",
            description: "Settings → Macros → \(slot.action.titleKey), shortcut \(slot.index + 1). A global shortcut such as F16, cmd+shift+d or ctrl+opt+r, or a special key on its own: mic, dnd or spotlight (Voice Hub maps it to a free F13–F20 key while it runs; its macOS function does not work meanwhile). none clears it. Plain typing keys need cmd, opt or ctrl, and standard macOS shortcuts are refused. status: active, off (dictation while Whisper is off), duplicate (an earlier slot has the same shortcut), taken (another app uses it) or failed (including a special key that could not be mapped).",
            section: "Macros",
            defaultValue: { _ in isDefaultSlot ? .string(ShortcutParser.format(.default)) : .null },
            read: { backend in .optional(backend.macroBindings.shortcut(slot).map(ShortcutParser.format)) },
            extras: { backend in
                let current = backend.macroBindings.shortcut(slot)
                // A special key cleared from this slot whose mapping a
                // keyboard kept (#19); null otherwise.
                let leftMapped = SpecialKey.allCases.first { backend.specialKeysLeftMapped[$0] == slot }
                return ["display": .optional(current?.display),
                        "status": current == nil ? .null : .optional(registrationStatus(backend.macroRegistration[slot])),
                        "warning": .optional(leftMapped.map { SpecialKeyMessage.stillMapped(shown: $0.titleKey).english })]
            },
            write: { backend, value in
                let shortcut: HotkeyConfig?
                if value == .null {
                    shortcut = nil
                } else {
                    guard let text = SettingValue.text(value) else {
                        throw invalid(key, value, ShortcutParser.Failure.empty.message)
                    }
                    do { shortcut = try ShortcutParser.parse(text) } catch let failure as ShortcutParser.Failure {
                        throw invalid(key, value, failure.message,
                                      details: ["examples": .array(ShortcutParser.examples.map(JSONValue.string))])
                    }
                }
                guard shortcut != backend.macroBindings.shortcut(slot) else { return false }
                if let refusal = backend.macroShortcutRefusal(shortcut, for: slot)
                    ?? backend.setMacroShortcut(shortcut, for: slot) {
                    throw invalid(key, value, refusal.english)
                }
                return true
            })
    }

    static func registrationStatus(_ registration: MacroRegistration?) -> String? {
        guard let registration else { return nil }
        if registration.takenElsewhere { return "taken" }
        switch registration {
        case .active: return "active"
        case .off: return "off"
        case .duplicate: return "duplicate"
        case .failed, .specialKeyUnavailable: return "failed"
        }
    }

    /// A per-app audio device: `automatic` (the empty selection) or a device
    /// by uid or exact name. A saved device that is unplugged stays selected.
    private static func device(_ key: String, input: Bool, title: String, automatic: String,
                               description: String) -> SettingDefinition {
        func current(_ backend: SettingsBackend) -> String { input ? backend.inputDeviceUID : backend.outputDeviceUID }
        return SettingDefinition(
            key: key, type: .device, title: title, description: description, section: "Audio Devices",
            defaultValue: { _ in .string(automatic) },
            allowed: { backend in
                [.string(automatic)] + backend.settingsDevices(input: input).map { .string($0.uid) }
            },
            read: { backend in .string(current(backend).isEmpty ? automatic : current(backend)) },
            extras: { backend in
                let uid = current(backend)
                guard !uid.isEmpty else { return ["display": .string(input ? "Automatic" : "System default")] }
                let name = backend.settingsDevices(input: input).first { $0.uid == uid }?.name
                return ["display": .string(name ?? "Saved device (not connected)")]
            },
            write: { backend, value in
                let devices = backend.settingsDevices(input: input)
                let available: JSONValue = .array(devices.map { ["uid": .string($0.uid), "name": .string($0.name)] })
                let kind = input ? "microphone" : "speaker"
                let wanted: String
                if value == .null {
                    wanted = ""
                } else {
                    guard let text = SettingValue.text(value) else {
                        throw invalid(key, value, "Name a connected \(kind) or \(automatic).",
                                      details: ["available": available])
                    }
                    switch DeviceMatch.resolve(text, devices: devices, saved: current(backend)) {
                    case .automatic: wanted = ""
                    case .device(let uid): wanted = uid
                    case .ambiguous:
                        throw invalid(key, value, "Several connected devices have that name. Use the uid instead.",
                                      details: ["available": available])
                    case .none:
                        let names = devices.map(\.name)
                        throw invalid(key, value, "No connected \(kind) matches it. Use \(automatic)\(names.isEmpty ? "" : ", or one of: \(names.joined(separator: ", "))").",
                                      details: ["available": available])
                    }
                }
                guard wanted != current(backend) else { return false }
                if input {
                    try requireIdleDictation(backend)
                    backend.inputDeviceUID = wanted
                } else {
                    backend.outputDeviceUID = wanted
                }
                return true
            })
    }

    #endif

    /// The Settings pane disables the model, language and microphone pickers
    /// while dictation runs; the command line respects the same rule.
    private static func requireIdleDictation(_ backend: SettingsBackend) throws {
        guard backend.sttState == .idle else {
            throw ControlError(.busy, "Dictation is in progress. Try again when it has finished.")
        }
    }

    private static func invalid(_ key: String, _ value: JSONValue, _ explanation: String,
                                allowed: [JSONValue]? = nil,
                                details extra: [String: JSONValue] = [:]) -> ControlError {
        var details = extra
        details["key"] = .string(key)
        if let allowed { details["allowed"] = .array(allowed) }
        return ControlError(.invalidArgument, "\(SettingValue.describe(value)) is not a valid value for \(key). \(explanation)",
                            hint: "See the setting with: voice-hub settings get \(key)",
                            details: .object(details))
    }

    private static func joined(_ values: [JSONValue]) -> String {
        values.compactMap(\.stringValue).joined(separator: ", ")
    }
}

// MARK: - Value parsing

/// Reads a value as a user typed it ("on", "1.25", "cmd+shift+d") or as JSON.
enum SettingValue {
    /// The same rules as the #101 consent check, so no spelling the registry
    /// accepts as "on" can pass that check as something else.
    static func bool(_ value: JSONValue) -> Bool? { ControlConsent.bool(value) }

    /// Accepts "1.25", "1,25", "1.25x" and "1.25×".
    static func number(_ value: JSONValue) -> Double? {
        switch value {
        case .number(let number): return number.isFinite ? number : nil
        case .string(let text):
            var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleaned.hasSuffix("×") || cleaned.hasSuffix("x") {
                cleaned = String(cleaned.dropLast()).trimmingCharacters(in: .whitespaces)
            }
            cleaned = cleaned.replacingOccurrences(of: ",", with: ".")
            guard let number = Double(cleaned), number.isFinite else { return nil }
            return number
        default: return nil
        }
    }

    static func int(_ value: JSONValue) -> Int? {
        switch value {
        case .number: return value.intValue
        case .string(let text): return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    static func text(_ value: JSONValue) -> String? {
        value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// How a rejected value is quoted back in an error message.
    static func describe(_ value: JSONValue) -> String {
        if case .string(let text) = value { return "“\(text)”" }
        return value.encodedString()
    }
}

#if !os(Linux)
/// How a typed device name or uid matched the connected devices.
enum DeviceMatch: Equatable {
    case automatic
    case device(uid: String)
    case ambiguous
    case none

    static let automaticWords: Set<String> = ["automatic", "system", "default", "none"]

    /// uid (exact, then any case), then exact name, then name in any case. The
    /// saved uid of an unplugged device still matches itself.
    static func resolve(_ text: String, devices: [Services.AudioDeviceOption], saved: String) -> DeviceMatch {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if wanted.isEmpty || automaticWords.contains(wanted.lowercased()) { return .automatic }
        if devices.contains(where: { $0.uid == wanted }) || (!saved.isEmpty && wanted == saved) {
            return .device(uid: wanted)
        }
        if let device = devices.first(where: { $0.uid.caseInsensitiveCompare(wanted) == .orderedSame }) {
            return .device(uid: device.uid)
        }
        for sameName in [devices.filter { $0.name == wanted },
                         devices.filter { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }] {
            if sameName.count == 1 { return .device(uid: sameName[0].uid) }
            if sameName.count > 1 { return .ambiguous }
        }
        return .none
    }
}

#endif

extension TTSEngine {
    /// Lower-case name used by the command line and the API ("kokoro", "piper").
    var wireName: String { rawValue.lowercased() }
}

// MARK: - The live app

#if os(Linux)
extension VoiceAppState: SettingsBackend {
    var settingsKokoroInstalled: Bool { ModelCatalog.kokoroAvailable() }
}
#else
extension VoiceAppState: SettingsBackend {
    /// The speech server values live in UserDefaults, read and written by the
    /// same store as the Models pane. Tokens are in the Keychain and are not
    /// reachable from here.
    var speechServerSettings: SpeechServerSettings { SettingsRegistry.serverStore().load() }

    /// The registry's `set` runs on the main thread (`call.onMain`), and the
    /// main thread never waits for the list's owner: the choice is handed to
    /// the owner (`enqueue`) and this returns at once. `settings set
    /// speech.engine` does not come here in any spelling: the control handler
    /// writes it off the main thread and waits for the answer
    /// (`SettingsControlCommands.set`, `SettingsRegistry.saveSpeechEngine`).
    func saveSpeechServerLocation(_ location: SpeechEngineLocation) throws {
        SpeechServerWriter.owner(of: SettingsRegistry.serverStore()).enqueue(keys: nil, { tx in
            SpeechServerEdits().setLocation(location, in: tx).saved
        }, then: { saved in
            if !saved { Diagnostics.log("Speech servers: the engine choice could not be saved", to: Paths.diagnosticLog) }
        })
    }

    func settingsSelectEngine(_ engine: TTSEngine) {
        ttsEngine = engine
        let voices = settingsVoices(for: engine)
        guard !voices.contains(ttsVoice) else { return }
        let fallback = settingsDefaultVoice(for: engine)
        setVoice(voices.contains(fallback) ? fallback : voices.first ?? fallback)
    }

    func settingsVoices(for engine: TTSEngine) -> [String] {
        switch engine {
        case .kokoro: return KokoroVoiceCatalog.availableNames
        case .piper: return Services.availablePiperVoices()
        }
    }

    func settingsDefaultVoice(for engine: TTSEngine) -> String {
        switch engine {
        case .kokoro: return KokoroVoiceCatalog.defaultName
        case .piper: return Paths.piperDefaultVoice
        }
    }

    func settingsLookupVoice(_ raw: String, engine: TTSEngine) -> ReadAloudVoiceLookup {
        ReadAloudVoices.lookup(raw, engine: engine,
                               piperVoices: engine == .piper ? Services.availablePiperVoices() : [])
    }

    func settingsDevices(input: Bool) -> [Services.AudioDeviceOption] {
        input ? Services.availableInputDevices() : Services.availableOutputDevices()
    }

    var settingsKokoroInstalled: Bool { ModelCatalog.kokoroAvailable() }

    func settingsDefaultDeviceUID(input: Bool) -> String? {
        Services.defaultDeviceUID(input: input)
    }

    /// The theme lives in UserDefaults (the Settings pane and the menu-bar
    /// icon observe it there), not in the app state.
    var settingsVisualTheme: VisualTheme {
        get { ThemePreferences.resolve(defaults: .standard).theme }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: VisualTheme.defaultsKey) }
    }

    /// Settings › Appearance › Accent colour (the kit's key, in Voice Hub's defaults).
    var settingsAccentChoice: AccentChoice {
        get { ThemePreferences.resolve(defaults: .standard).accentChoice }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: AccentChoice.defaultsKey) }
    }

    /// Settings › Appearance › CRT refresh sweep (the stored switch, not
    /// whether it runs right now).
    var settingsCRTSweep: Bool {
        get { ThemePreferences.resolve(defaults: .standard).crtSweepEnabled }
        set { UserDefaults.standard.set(newValue, forKey: ThemePreferences.sweepDefaultsKey) }
    }

    var settingsColouredMenuBarIcon: Bool {
        get { UserDefaults.standard.object(forKey: MenuBarIconStyle.colouredDefaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: MenuBarIconStyle.colouredDefaultsKey) }
    }

    /// An explicitly requested read-aloud voice for the current engine
    /// (`tts.speak --voice`), resolved strictly. Throws `not_found` listing the
    /// voices that exist. Main thread.
    func resolveReadAloudVoice(_ raw: String) throws -> ResolvedReadAloudVoice {
        let engine = ttsEngine
        let available = JSONValue.array(settingsVoices(for: engine).map(JSONValue.string))
        switch settingsLookupVoice(raw, engine: engine) {
        case .found(let voice):
            return voice
        case .unavailable(let reason):
            throw ControlError(.notFound, "The voice \(raw) is not available in this build: \(reason)",
                               hint: "List the voices with: voice-hub voices", details: ["available": available])
        case .unknown:
            throw ControlError(.notFound, "\(engine.rawValue) has no voice called \(raw).",
                               hint: "List the voices with: voice-hub voices", details: ["available": available])
        }
    }
}
#endif

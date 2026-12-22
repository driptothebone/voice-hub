import Carbon
import VoiceHubControl
import XCTest
@testable import VoiceCore
import TicToolsTheme

/// `voice-hub settings list/get/set` and `audio.devices` (spec §3 WP-D, §5):
/// every frozen key is described, values typed by a person parse, invalid
/// values explain the allowed ones, and setting the current value is a no-op.
/// Runs against a fake backend, so nothing touches the live app.
final class SettingsRegistryTests: XCTestCase {
    private var backend: FakeSettingsBackend!
    private var registry: SettingsRegistry { SettingsRegistry(backend: backend) }

    override func setUp() {
        backend = FakeSettingsBackend()
    }

    override func tearDown() {
        backend.close()
        backend = nil
        super.tearDown()
    }

    // MARK: Helpers

    @discardableResult
    private func set(_ key: String, _ value: JSONValue,
                     file: StaticString = #filePath, line: UInt = #line) -> (value: JSONValue?, changed: Bool?) {
        do {
            let result = try registry.set(key, to: value)
            return (result["setting"]?["value"], result["changed"]?.boolValue)
        } catch {
            XCTFail("set \(key) \(value) failed: \(error)", file: file, line: line)
            return (nil, nil)
        }
    }

    private func refusal(_ key: String, _ value: JSONValue,
                         file: StaticString = #filePath, line: UInt = #line) -> ControlError? {
        do {
            _ = try registry.set(key, to: value)
            XCTFail("set \(key) \(value) should fail", file: file, line: line)
        } catch let error as ControlError {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
        return nil
    }

    private func info(_ key: String) throws -> JSONValue { try registry.get(key) }

    // MARK: Discovery

    /// The frozen key names (spec §5), in Settings order, with their types.
    private let frozenKeys: [(String, String)] = [
        ("tts.engine", "enum"), ("tts.voice", "string"), ("tts.speed", "number"),
        ("stt.model", "enum"), ("stt.language", "enum"), ("dictation.sound", "bool"),
        ("dictation.insertion_mode", "enum"), ("dictation.auto_copy", "bool"),
        ("shortcuts.dictation.1", "shortcut"), ("shortcuts.dictation.2", "shortcut"),
        ("shortcuts.read_selection.1", "shortcut"), ("shortcuts.read_selection.2", "shortcut"),
        ("shortcuts.pause_resume.1", "shortcut"), ("shortcuts.pause_resume.2", "shortcut"),
        ("shortcuts.stop_speech.1", "shortcut"), ("shortcuts.stop_speech.2", "shortcut"),
        ("audio.microphone", "device"), ("audio.speaker", "device"),
        ("interface.theme", "enum"), ("interface.coloured_menu_bar_icon", "bool"),
        ("interface.accent_colour", "enum"), ("interface.crt_sweep", "bool"),
        ("interface.language", "enum"), ("interface.show_in_dock", "bool"),
        ("interface.show_in_menu_bar", "bool"),
        ("engines.whisper", "bool"), ("engines.kokoro", "bool"), ("engines.piper", "bool"),
        ("network.api", "bool"), ("network.lan", "bool"), ("network.tailscale", "bool"),
        ("network.port", "int"), ("network.require_key_local", "bool"),
        ("speech.engine", "enum"),
    ]

    func testEveryFrozenKeyIsListedWithItsTypeAndDescription() throws {
        let listed = try XCTUnwrap(registry.list()["settings"]?.arrayValue)
        XCTAssertEqual(listed.compactMap { $0["key"]?.stringValue }, frozenKeys.map(\.0))
        let fields: Set<String> = ["key", "value", "type", "title", "description", "allowed", "min", "max",
                                   "step", "default", "applies", "section"]
        for (setting, (key, type)) in zip(listed, frozenKeys) {
            let object = try XCTUnwrap(setting.objectValue, key)
            XCTAssertTrue(fields.isSubset(of: Set(object.keys)), "\(key) misses \(fields.subtracting(object.keys))")
            XCTAssertEqual(object["type"]?.stringValue, type, key)
            XCTAssertFalse(object["title"]?.stringValue?.isEmpty ?? true, key)
            let description = try XCTUnwrap(object["description"]?.stringValue, key)
            XCTAssertTrue(description.hasPrefix("Settings → "), "\(key): tie the description to its Settings label")
            XCTAssertTrue(description.hasSuffix("."), key)
            XCTAssertFalse(description.contains(FileManager.default.homeDirectoryForCurrentUser.path), "\(key): no paths")
            XCTAssertFalse(object["section"]?.stringValue?.isEmpty ?? true, key)
            XCTAssertEqual(object["applies"]?.stringValue, key == "interface.language" ? "relaunch" : "live", key)
            if type == "enum" || type == "device" {
                XCTAssertFalse(object["allowed"]?.arrayValue?.isEmpty ?? true, "\(key) lists its allowed values")
            }
            XCTAssertNotNil(object["value"], key)
        }
    }

    func testDefaultsAndRangesMatchTheSpec() throws {
        XCTAssertEqual(try info("tts.speed")["default"], 1.0)
        XCTAssertEqual(try info("tts.speed")["min"], 0.5)
        XCTAssertEqual(try info("tts.speed")["max"], 2.0)
        XCTAssertEqual(try info("tts.speed")["step"], 0.05)
        XCTAssertEqual(try info("network.port")["min"], 1024)
        XCTAssertEqual(try info("network.port")["max"], 65535)
        XCTAssertEqual(try info("stt.model")["default"], "large-v3")
        XCTAssertEqual(try info("dictation.insertion_mode")["default"], "checked")
        XCTAssertEqual(try info("dictation.auto_copy")["default"], false)
        XCTAssertEqual(try info("network.require_key_local")["default"], false)
        XCTAssertEqual(try info("shortcuts.dictation.1")["default"], "f16")
        XCTAssertEqual(try info("shortcuts.dictation.2")["default"], .null)
        XCTAssertEqual(try info("audio.microphone")["default"], "automatic")
        XCTAssertEqual(try info("audio.speaker")["default"], "system")
        XCTAssertEqual(try info("stt.language")["allowed"], ["auto", "en", "fr", "es"])
        XCTAssertEqual(try info("dictation.insertion_mode")["allowed"], ["checked", "direct"])
        XCTAssertEqual(try info("interface.theme")["allowed"], ["standard", "retro"])
        XCTAssertEqual(try info("interface.theme")["default"], "retro")
        XCTAssertEqual(try info("interface.accent_colour")["allowed"], ["app", "system"])
        XCTAssertEqual(try info("interface.accent_colour")["default"], "app")
        XCTAssertEqual(try info("interface.crt_sweep")["default"], true)
        XCTAssertEqual(try info("interface.language")["allowed"], ["system", "en", "fr"])
    }

    func testUnknownKeyIsNotFoundAndListsTheKeys() {
        let attempts: [() throws -> Void] = [{ _ = try self.registry.get("tts.pitch") },
                                             { _ = try self.registry.set("nope", to: "on") }]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) { error in
                let control = error as? ControlError
                XCTAssertEqual(control?.code, .notFound)
                XCTAssertEqual(control?.details?["available"]?.arrayValue?.count, frozenKeys.count)
            }
        }
        XCTAssertNoThrow(try registry.get(" TTS.Speed "), "keys are trimmed and case-insensitive")
    }

    // MARK: Parsing

    func testBoolsAcceptEveryUsualSpelling() {
        for (text, expected) in [("on", true), ("off", false), ("TRUE", true), ("false", false), ("Yes", true),
                                 ("no", false), ("1", true), ("0", false)] {
            set("dictation.auto_copy", .string(text))
            XCTAssertEqual(backend.autoCopyTranscripts, expected, text)
        }
        set("dictation.auto_copy", .bool(true))
        XCTAssertTrue(backend.autoCopyTranscripts)
        set("dictation.auto_copy", 0)
        XCTAssertFalse(backend.autoCopyTranscripts)
        let error = refusal("dictation.auto_copy", "maybe")
        XCTAssertEqual(error?.code, .invalidArgument)
        XCTAssertTrue(error?.message.contains("on or off") == true, error?.message ?? "")
        XCTAssertEqual(error?.details?["key"], "dictation.auto_copy")
        XCTAssertEqual(refusal("dictation.auto_copy", 2)?.code, .invalidArgument)
    }

    func testSettingTheCurrentValueIsIdempotent() {
        XCTAssertEqual(set("dictation.sound", "on").changed, false, "already on")
        XCTAssertEqual(set("dictation.sound", "off").changed, true)
        XCTAssertEqual(set("dictation.sound", "off").changed, false)
        XCTAssertEqual(set("tts.speed", "1.0").changed, false)
        XCTAssertEqual(set("network.port", "8788").changed, false)
        XCTAssertEqual(set("interface.theme", "retro").changed, false)
        XCTAssertEqual(set("shortcuts.dictation.1", "F16").changed, false)
        XCTAssertEqual(set("audio.microphone", "automatic").changed, false)
        XCTAssertEqual(backend.calls.filter { !$0.hasPrefix("chime") }, [], "no setter ran for unchanged values")
        XCTAssertEqual(backend.calls, ["chime false"])
    }

    func testSpeedParsesSnapsAndRefusesOutOfRange() throws {
        XCTAssertEqual(set("tts.speed", "1.25").value, 1.25)
        XCTAssertEqual(set("tts.speed", "1,5").value, 1.5, "a decimal comma works too")
        XCTAssertEqual(set("tts.speed", "0.5x").value, 0.5)
        XCTAssertEqual(set("tts.speed", "2×").value, 2.0)
        XCTAssertEqual(set("tts.speed", .number(1.33)).value, 1.35, "rounded to the slider's 0.05 steps")
        XCTAssertEqual(backend.ttsSpeed, 1.35, accuracy: 0.0001)
        for bad: JSONValue in ["3", "0.25", "fast", "nan", "inf", "", .bool(true)] {
            let error = refusal("tts.speed", bad)
            XCTAssertEqual(error?.code, .invalidArgument, "\(bad)")
            XCTAssertEqual(error?.details?["min"], 0.5)
            XCTAssertEqual(error?.details?["max"], 2.0)
        }
        XCTAssertEqual(backend.ttsSpeed, 1.35, accuracy: 0.0001, "a refused value changes nothing")
    }

    func testEnumsMatchCaseInsensitivelyAndListAllowedValues() {
        XCTAssertEqual(set("tts.engine", "KOKORO").changed, false)
        let error = refusal("tts.engine", "piper")
        XCTAssertEqual(error?.code, .invalidArgument, "Piper is not installed")
        XCTAssertEqual(error?.details?["allowed"], ["kokoro"])
        XCTAssertTrue(error?.message.contains("Allowed: kokoro.") == true, error?.message ?? "")

        backend.availableTTSEngines = [.kokoro, .piper]
        XCTAssertEqual(set("tts.engine", "Piper").value, "piper")
        XCTAssertEqual(backend.ttsEngine, .piper)
        XCTAssertEqual(backend.ttsVoice, "en_US-ljspeech-high", "the voice follows the engine")

        XCTAssertEqual(set("dictation.insertion_mode", "Direct").value, "direct")
        XCTAssertFalse(backend.verifyBeforeInsert)
        XCTAssertEqual(set("dictation.insertion_mode", "checked").value, "checked")
        XCTAssertTrue(backend.verifyBeforeInsert)
        XCTAssertEqual(refusal("dictation.insertion_mode", "sometimes")?.details?["allowed"], ["checked", "direct"])
    }

    func testVoicesResolveStrictly() {
        XCTAssertEqual(set("tts.voice", "river").value, "River", "case-insensitive, stored by name")
        XCTAssertEqual(set("tts.voice", "am_liam").value, "Liam", "a raw id resolves to its name")
        XCTAssertEqual(set("tts.voice", "Liam").changed, false)

        let unknown = refusal("tts.voice", "Nobody")
        XCTAssertEqual(unknown?.code, .invalidArgument)
        XCTAssertEqual(unknown?.details?["allowed"], ["Emma", "River", "Liam"])
        XCTAssertTrue(unknown?.message.contains("Allowed: Emma, River, Liam.") == true, unknown?.message ?? "")
        let unserved = refusal("tts.voice", "Sakura")
        XCTAssertTrue(unserved?.message.contains("not available in this build") == true, unserved?.message ?? "")
        XCTAssertEqual(refusal("tts.voice", "")?.code, .invalidArgument)
        XCTAssertEqual(backend.ttsVoice, "Liam", "never another voice")

        backend.availableTTSEngines = [.kokoro, .piper]
        set("tts.engine", "piper")
        XCTAssertEqual(set("tts.voice", "EN_US-LJSPEECH-HIGH").changed, false)
        XCTAssertEqual(refusal("tts.voice", "River")?.code, .invalidArgument, "Kokoro names are not Piper voices")
    }

    func testDictationModelIsStrictAndWaitsForIdle() throws {
        XCTAssertEqual(set("stt.model", "large-v3").changed, false)
        let missing = refusal("stt.model", "large-v3-turbo")
        XCTAssertEqual(missing?.code, .invalidArgument, "not downloaded")
        XCTAssertEqual(missing?.details?["allowed"], ["large-v3"])
        XCTAssertEqual(missing?.hint, "See which models are downloaded with: voice-hub models list")

        backend.availableSTTModels = [STTModel(rawValue: "large-v3-turbo")]
        XCTAssertEqual(try info("stt.model")["allowed"], ["large-v3", "large-v3-turbo"], "large-v3 is always allowed")
        backend.sttState = .recording
        XCTAssertEqual(refusal("stt.model", "large-v3-turbo")?.code, .busy)
        backend.sttState = .idle
        XCTAssertEqual(set("stt.model", "LARGE-V3-TURBO").value, "large-v3-turbo")
        XCTAssertEqual(backend.calls.last, "model large-v3-turbo")

        backend.selectError = ControlError(.unavailable, "That model failed verification.")
        XCTAssertEqual(refusal("stt.model", "large-v3")?.code, .unavailable, "the app's own refusal comes through")
    }

    func testWhisperAPIAcceptsAllCanonicalCodesWithoutRestrictingToSettings() {
        XCTAssertEqual(WhisperLanguages.codes.count, 100)
        for language in WhisperLanguages.codes.union(["auto"]) {
            XCTAssertTrue(WhisperLanguages.supports(language))
            XCTAssertEqual(Services.whisperArguments(audioFile: "a.wav", modelPath: "m.bin", language: language).last,
                           language)
        }
        for language in ["de", "haw", "yue", "jw", "nn"] { XCTAssertTrue(WhisperLanguages.supports(language)) }
        for language in ["", "xx", "en-US", "English", "EN", " en", "--help", "jv"] {
            XCTAssertFalse(WhisperLanguages.supports(language))
        }
    }

    func testDictationLanguageDefaultsAndOverridesReachWhisperUnchanged() {
        XCTAssertEqual(DictationLanguages.all.first?.code, "auto")
        XCTAssertEqual(DictationLanguages.all.first?.name, "Auto-detect")
        XCTAssertEqual(DictationLanguages.resolve(), "auto")
        for saved in ["en", "fr", "es", "auto"] {
            XCTAssertEqual(DictationLanguages.resolve(saved: saved), saved)
            XCTAssertEqual(DictationLanguages.resolve(requested: "auto", saved: saved), "auto")
            XCTAssertEqual(DictationLanguages.resolve(requested: "fr", saved: saved), "fr")
            let arguments = Services.whisperArguments(audioFile: "a.wav", modelPath: "m.bin", language: saved)
            XCTAssertEqual(arguments, ["-m", "m.bin", "-f", "a.wav", "--no-timestamps", "-l", saved])
        }
    }

    func testDictationLanguage() throws {
        XCTAssertEqual(try info("stt.language")["default"], "auto")
        XCTAssertEqual(set("stt.language", "AUTO").value, "auto")
        XCTAssertEqual(set("stt.language", "FR").value, "fr")
        XCTAssertEqual(refusal("stt.language", "de")?.details?["allowed"], ["auto", "en", "fr", "es"])
        backend.sttState = .transcribing
        XCTAssertEqual(refusal("stt.language", "es")?.code, .busy)
        XCTAssertEqual(backend.sttLanguage, "fr")
    }

    func testShortcutsParseClearAndReportStatus() throws {
        let readSelection = MacroSlot(.readSelection, 0)
        XCTAssertEqual(set("shortcuts.read_selection.1", "ctrl+opt+r").value, "ctrl+opt+r")
        XCTAssertEqual(backend.macroBindings.shortcut(readSelection),
                       HotkeyConfig(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey)))
        XCTAssertEqual(set("shortcuts.read_selection.1", "⌃⌥R").changed, false, "the same shortcut, typed with symbols")
        XCTAssertNotNil(try info("shortcuts.read_selection.1")["display"]?.stringValue)

        backend.macroRegistration[readSelection] = .failed(OSStatus(eventHotKeyExistsErr))
        XCTAssertEqual(try info("shortcuts.read_selection.1")["status"], "taken")
        backend.macroRegistration[readSelection] = .active
        XCTAssertEqual(try info("shortcuts.read_selection.1")["status"], "active")
        XCTAssertEqual(try info("shortcuts.stop_speech.2")["status"], .null, "unassigned")

        XCTAssertEqual(try info("shortcuts.dictation.1")["value"], "f16")
        XCTAssertEqual(try info("shortcuts.dictation.1")["display"], "F16")
        XCTAssertEqual(set("shortcuts.dictation.1", "none").value, .null)
        XCTAssertNil(backend.macroBindings.shortcut(MacroSlot(.toggleDictation, 0)))
        XCTAssertEqual(set("shortcuts.dictation.2", "F13").value, "f13")
        XCTAssertEqual(set("shortcuts.dictation.2", .null).value, .null, "JSON null clears as well")

        let refused = refusal("shortcuts.stop_speech.1", "cmd+c")
        XCTAssertEqual(refused?.code, .invalidArgument)
        XCTAssertTrue(refused?.message.contains("standard macOS shortcut") == true, refused?.message ?? "")
        XCTAssertTrue(refusal("shortcuts.stop_speech.1", "d")?.message.contains("would stop you typing it") == true)
        XCTAssertEqual(refusal("shortcuts.stop_speech.1", "")?.code, .invalidArgument)
    }

    /// Special keys (#6): typed by name, shown by name, refused like the
    /// recorder refuses them.
    func testSpecialKeyShortcutsByName() throws {
        let stopSpeech = MacroSlot(.stopSpeech, 0)
        XCTAssertEqual(set("shortcuts.stop_speech.1", "mic").value, "mic")
        XCTAssertEqual(backend.macroBindings.shortcut(stopSpeech), .special(.mic))
        XCTAssertEqual(try info("shortcuts.stop_speech.1")["display"], "Mic key", "the name, never the F-key behind it")
        XCTAssertEqual(set("shortcuts.stop_speech.1", "Mic key").changed, false, "the same key, typed as Settings shows it")
        XCTAssertEqual(set("shortcuts.pause_resume.2", "spotlight").value, "spotlight")

        let taken = refusal("shortcuts.read_selection.1", "mic")
        XCTAssertEqual(taken?.code, .invalidArgument)
        XCTAssertTrue(taken?.message.hasSuffix("Mic key is also used by Stop speech.") == true, taken?.message ?? "")
        XCTAssertNil(backend.macroBindings.shortcut(MacroSlot(.readSelection, 0)), "refused, so nothing changed")

        backend.specialKeyProblems[.doNotDisturb] = .noFreeKey
        let full = refusal("shortcuts.read_selection.1", "dnd")
        XCTAssertTrue(full?.message.contains("No free F13–F20 key is left for Do Not Disturb key.") == true, full?.message ?? "")
        XCTAssertTrue(refusal("shortcuts.read_selection.1", "cmd+dnd")?.message.contains("one-press key") == true)

        backend.macroRegistration[stopSpeech] = .specialKeyUnavailable(.unavailable)
        XCTAssertEqual(try info("shortcuts.stop_speech.1")["status"], "failed")
        XCTAssertEqual(set("shortcuts.stop_speech.1", "none").value, .null)
        XCTAssertEqual(set("shortcuts.read_selection.1", "mic").value, "mic", "free again once cleared")
    }

    /// #19: a clear that a keyboard did not take is still a clear (the slot
    /// is empty, `changed` is true), and the slot's `warning` says the key's
    /// macOS function did not come back everywhere, until it does.
    func testAClearThatAKeyboardKeptIsReportedOnTheSlot() throws {
        XCTAssertEqual(try info("shortcuts.stop_speech.1")["warning"], .null, "nothing to report")
        _ = set("shortcuts.stop_speech.1", "mic")
        backend.specialKeyRemovalsKept = [.mic]
        let cleared = set("shortcuts.stop_speech.1", "none")
        XCTAssertEqual(cleared.value, .null)
        XCTAssertEqual(cleared.changed, true)
        XCTAssertNil(backend.macroBindings.shortcut(MacroSlot(.stopSpeech, 0)))
        XCTAssertEqual(try info("shortcuts.stop_speech.1")["warning"],
                       .string(SpecialKeyMessage.stillMapped(shown: "Mic key").english))
        XCTAssertEqual(try info("shortcuts.stop_speech.2")["warning"], .null, "only on the slot it was cleared from")

        // Assigned again elsewhere: wanted again, so nothing is left over.
        backend.specialKeyRemovalsKept = []
        _ = set("shortcuts.read_selection.1", "mic")
        XCTAssertEqual(try info("shortcuts.stop_speech.1")["warning"], .null)
    }

    /// Review 2, follow-up 1: the preview was fine but the write did not land
    /// on every keyboard. The command fails and the slot keeps its shortcut.
    func testASpecialKeyWhoseMappingDidNotLandIsRefusedAndTheSlotKeepsItsShortcut() throws {
        let slot = MacroSlot(.readSelection, 0)
        let f15 = try ShortcutParser.parse("f15")
        _ = set("shortcuts.read_selection.1", "f15")
        XCTAssertEqual(backend.macroBindings.shortcut(slot), f15)
        backend.specialKeyWritesFail = [.spotlight]
        let refused = refusal("shortcuts.read_selection.1", "spotlight")
        XCTAssertEqual(refused?.code, .invalidArgument)
        XCTAssertTrue(refused?.message.contains("Voice Hub could not change the key mapping for Spotlight key.") == true,
                      refused?.message ?? "")
        XCTAssertEqual(backend.macroBindings.shortcut(slot), f15, "the old shortcut stays")
    }

    func testDevicesMatchByUIDOrNameAndListConnectedOnes() throws {
        XCTAssertEqual(try info("audio.microphone")["value"], "automatic")
        XCTAssertEqual(try info("audio.microphone")["allowed"], ["automatic", "BuiltInMic", "USB-1"])
        XCTAssertEqual(set("audio.microphone", "Yeti").value, "USB-1", "exact name")
        XCTAssertEqual(try info("audio.microphone")["display"], "Yeti")
        XCTAssertEqual(set("audio.microphone", "usb-1").changed, false, "uid in any case")
        XCTAssertEqual(set("audio.microphone", "macbook pro microphone").value, "BuiltInMic", "name in any case")
        XCTAssertEqual(set("audio.microphone", "Automatic").value, "automatic")
        XCTAssertEqual(backend.inputDeviceUID, "")

        let missing = refusal("audio.microphone", "AirPods")
        XCTAssertEqual(missing?.code, .invalidArgument)
        XCTAssertEqual(missing?.details?["available"]?.arrayValue?.first?["name"], "MacBook Pro Microphone")
        XCTAssertTrue(missing?.message.contains("MacBook Pro Microphone, Yeti") == true, missing?.message ?? "")

        backend.inputs.append(.init(uid: "USB-2", name: "Yeti"))
        XCTAssertTrue(refusal("audio.microphone", "Yeti")?.message.contains("Use the uid") == true)
        backend.sttState = .recording
        XCTAssertEqual(refusal("audio.microphone", "USB-2")?.code, .busy, "Settings disables this while recording")
        backend.sttState = .idle

        XCTAssertEqual(set("audio.speaker", "Studio Display").value, "DisplaySpeakers")
        XCTAssertEqual(set("audio.speaker", "system").value, "system")
        XCTAssertEqual(set("audio.speaker", "DisplaySpeakers").value, "DisplaySpeakers")
        backend.outputs.removeAll { $0.uid == "DisplaySpeakers" }
        XCTAssertEqual(try info("audio.speaker")["display"], "Saved device (not connected)")
        XCTAssertEqual(set("audio.speaker", "DisplaySpeakers").changed, false, "an unplugged saved device keeps its uid")
    }

    func testInterfaceSettings() throws {
        XCTAssertEqual(set("interface.theme", "Standard").value, "standard")
        XCTAssertEqual(backend.settingsVisualTheme, .standard)
        XCTAssertEqual(refusal("interface.theme", "dark")?.details?["allowed"], ["standard", "retro"])
        set("interface.coloured_menu_bar_icon", "off")
        XCTAssertFalse(backend.settingsColouredMenuBarIcon)
        XCTAssertEqual(set("interface.accent_colour", "System").value, "system")
        XCTAssertEqual(backend.settingsAccentChoice, .system)
        XCTAssertEqual(refusal("interface.accent_colour", "blue")?.details?["allowed"], ["app", "system"])
        set("interface.crt_sweep", "off")
        XCTAssertFalse(backend.settingsCRTSweep)
        set("interface.show_in_dock", "yes")
        XCTAssertTrue(backend.showInDock)
        XCTAssertEqual(try info("interface.show_in_dock")["default"], false)
        XCTAssertEqual(try info("interface.show_in_menu_bar")["default"], true)
        set("interface.show_in_menu_bar", "off")
        XCTAssertFalse(backend.showInMenuBar)
        XCTAssertEqual(set("interface.language", "FR").value, "fr")
        XCTAssertEqual(backend.appLanguage, "fr")
        XCTAssertEqual(try info("interface.language")["applies"], "relaunch")
    }

    /// Whisper off would discard a recording or queued dictation: refused
    /// with busy, and nothing is switched.
    func testWhisperOffIsRefusedWhileDictationWouldBeDiscarded() {
        backend.hasCancellableDictation = true
        let refused = refusal("engines.whisper", "off")
        XCTAssertEqual(refused?.code, .busy)
        XCTAssertEqual(refused?.hint, "Finish it with: voice-hub dictation stop, or discard it with: voice-hub dictation cancel --yes")
        XCTAssertTrue(backend.whisperLoaded)
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("models whisper") })
        backend.hasCancellableDictation = false
        XCTAssertEqual(set("engines.whisper", "off").changed, true)
    }

    /// With no model installed Whisper is not usable, but its saved switch is
    /// still on; turning it off must save, not count as "already off".
    func testWhisperOffIsSavedEvenWithoutAModel() throws {
        backend.whisperModelInstalled = false
        backend.whisperLoaded = false
        backend.whisperDesired = true
        XCTAssertEqual(set("engines.whisper", "off").changed, true)
        XCTAssertFalse(backend.whisperDesired)
        XCTAssertEqual(try info("engines.whisper")["value"], false)
        XCTAssertEqual(backend.calls.filter { $0.hasPrefix("models whisper") }, ["models whisper=false"])
    }

    func testEnginesNeedTheirModel() {
        set("engines.whisper", "off")
        XCTAssertFalse(backend.whisperLoaded)
        backend.whisperModelInstalled = false
        let whisper = refusal("engines.whisper", "on")
        XCTAssertEqual(whisper?.code, .unavailable)
        XCTAssertEqual(whisper?.hint, "Download it with: voice-hub models download large-v3")
        XCTAssertEqual(set("engines.whisper", "off").changed, false, "turning it off needs no model")

        XCTAssertEqual(refusal("engines.piper", "on")?.code, .unavailable)
        backend.piperAvailable = true
        set("engines.piper", "on")
        XCTAssertTrue(backend.piperLoaded)
        set("engines.kokoro", "off")
        XCTAssertFalse(backend.kokoroLoaded)
        XCTAssertEqual(backend.calls.filter { $0.hasPrefix("models") },
                       ["models whisper=false", "models piper=true", "models kokoro=false"])
    }

    /// The same rule as `models.enable kokoro`: a missing model can't be turned on.
    func testKokoroNeedsItsModelToTurnOn() {
        backend.kokoroLoaded = false
        backend.settingsKokoroInstalled = false
        let kokoro = refusal("engines.kokoro", "on")
        XCTAssertEqual(kokoro?.code, .unavailable)
        XCTAssertEqual(kokoro?.hint, "See which models are installed with: voice-hub models list")
        XCTAssertFalse(backend.kokoroLoaded, "a refusal changes nothing")
        XCTAssertEqual(backend.calls, [])

        backend.kokoroLoaded = true
        XCTAssertEqual(set("engines.kokoro", "off").changed, true, "turning it off needs no model")
        backend.settingsKokoroInstalled = true
        XCTAssertEqual(set("engines.kokoro", "on").changed, true)
        XCTAssertTrue(backend.kokoroLoaded)
    }

    func testNetworkSettings() {
        set("network.api", "on")
        XCTAssertTrue(backend.serverEnabled)
        set("network.lan", "on")
        XCTAssertEqual(backend.serverBindScope, ServerBindScope(lan: true, tailscale: false))
        set("network.tailscale", "true")
        XCTAssertEqual(backend.serverBindScope, .network)
        XCTAssertEqual(set("network.port", "9000").value, 9000)
        XCTAssertEqual(set("network.port", 9001).value, 9001)
        for bad: JSONValue in ["80", "70000", "port", .number(9000.5)] {
            XCTAssertEqual(refusal("network.port", bad)?.code, .invalidArgument, "\(bad)")
        }
        XCTAssertEqual(backend.serverPort, 9001)
        set("network.require_key_local", "on")
        XCTAssertTrue(backend.requireLocalKey)
    }

    func testTheSpeechEngineIsValidatedIdempotentAndKeepsTheListAndTokensOut() throws {
        XCTAssertEqual(try info("speech.engine")["value"], "this_mac")
        XCTAssertEqual(try info("speech.engine")["servers"], .array([]))

        XCTAssertEqual(set("speech.engine", "SERVERS").value, "servers")
        XCTAssertEqual(backend.speechServerSettings.location, .servers)
        XCTAssertEqual(set("speech.engine", "servers").changed, false)
        XCTAssertEqual(refusal("speech.engine", "cloud")?.code, .invalidArgument)
        XCTAssertEqual(refusal("speech.engine", "remote")?.code, .invalidArgument, "only current values can be set")
        XCTAssertEqual(set("speech.engine", "this_mac").changed, true)

        // The old one-server keys are gone, and no setting can carry a token.
        for key in ["gx.engine", "gx.host", "gx.port"] {
            XCTAssertNil(SettingsRegistry.definition(key), key)
        }
        for key in SettingsRegistry.keys where key.hasPrefix("speech.") {
            XCTAssertFalse(key.contains("key") || key.contains("token"), key)
        }
    }

    /// The list lives only in memory (`TestDefaults`, #34): this test is
    /// about the registry reading the pane's store, not about persistence,
    /// so a list write the preferences daemon drops on a loaded machine
    /// can't change the order it checks (#16, #21, #29).
    func testTheSpeechEngineUsesTheSameStoreAsThePaneAndListsTheServersInOrder() throws {
        let (defaults, suite) = ThrowawayDefaults.make("voicehub.server-registry") { TestDefaults(suite: $0, storage: .memory) }
        defer { assertNothingReachedThePlatform(defaults); ThrowawayDefaults.remove(suite) }
        let store = SpeechServerSettingsStore(defaults: defaults)
        let studio = SpeechServer(id: "a1", name: "Studio Linux", host: "100.64.0.7")
        let laptop = SpeechServer(id: "b2", reportedName: "Laptop", host: "", port: 9001)
        try store.save(SpeechServerSettings(location: .thisMac, servers: [studio, laptop]))
        backend.serverStore = store
        set("speech.engine", "servers")
        XCTAssertEqual(store.load(), SpeechServerSettings(location: .servers, servers: [studio, laptop]))
        XCTAssertEqual(try info("speech.engine")["servers"], .array([
            ["id": "a1", "name": "Studio Linux", "host": "100.64.0.7", "port": 8788],
            ["id": "b2", "name": "Laptop", "host": .null, "port": 9001],
        ]))
    }

    /// Review pass 4, finding 1: the control handler's background route for
    /// the engine choice follows the registry's own key, so every spelling
    /// `definition` accepts takes it, and the reply names the registry's key.
    func testEverySpellingOfTheEngineKeyTakesTheBackgroundRoute() {
        for key in ["speech.engine", "SPEECH.ENGINE", " speech.engine ", "Speech.Engine\n"] {
            let change = SettingsRegistry.speechEngineChange(key: key, value: "Servers")
            XCTAssertEqual(change?.key, "speech.engine", key)
            XCTAssertEqual(change?.location, .servers, key)
            XCTAssertEqual(SettingsRegistry.speechEngineChange(key: key, value: "this_mac")?.location, .thisMac, key)
        }
        XCTAssertNil(SettingsRegistry.speechEngineChange(key: "SPEECH.ENGINE", value: "cloud"), "the registry refuses it on its own")
        XCTAssertNil(SettingsRegistry.speechEngineChange(key: "speech.engines", value: "servers"))
        XCTAssertNil(SettingsRegistry.speechEngineChange(key: "tts.speed", value: "servers"))
    }

    // MARK: audio.devices

    func testAudioDevicesMarkTheSelectedAndDefaultDevices() throws {
        backend.outputDeviceUID = "DisplaySpeakers"
        let result = SettingsControlCommands.devicesJSON(backend)
        XCTAssertEqual(result["microphone"], "automatic")
        XCTAssertEqual(result["speaker"], "DisplaySpeakers")
        let inputs = try XCTUnwrap(result["inputs"]?.arrayValue)
        XCTAssertEqual(inputs.first, ["uid": "BuiltInMic", "name": "MacBook Pro Microphone",
                                      "selected": false, "default": true])
        let outputs = try XCTUnwrap(result["outputs"]?.arrayValue)
        XCTAssertEqual(outputs.compactMap { $0["selected"]?.boolValue }, [false, true])
        XCTAssertEqual(outputs.compactMap { $0["default"]?.boolValue }, [true, false])
    }

    // MARK: Control handlers

    func testHandlersAreRoutedAndValidateArgumentsBeforeTouchingTheApp() throws {
        for name in ["settings.list", "settings.get", "settings.set", "audio.devices"] {
            XCTAssertNotNil(AppControlRouter.handlers[name], name)
        }
        func run(_ cmd: String, _ args: JSONValue) -> ControlResult? {
            let recorder = ControlReplyRecorder()
            AppControlRouter.dispatch(ControlIncoming(request: ControlRequest(cmd: cmd, args: args), body: Data(),
                                                      peerUID: getuid()),
                                      reply: recorder.replier(), appState: nil)
            // Handlers hop to the main queue, which is this test's own thread:
            // spin it rather than block it.
            let deadline = Date().addingTimeInterval(3)
            while !recorder.closed && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return recorder.result
        }
        XCTAssertEqual(run("settings.get", [:])?.error?.code, .invalidArgument)
        XCTAssertEqual(run("settings.set", ["key": "tts.speed"])?.error?.code, .invalidArgument, "missing value")
        let listed = run("settings.list", [:])
        XCTAssertEqual(listed?.ok, false, "no app state in this test: the handler waits for the main thread")
        XCTAssertEqual(listed?.error?.code, .internalError)
    }
}

// MARK: - Pure helpers behind the registry and the read-aloud paths

final class ReadAloudSpeedTests: XCTestCase {
    func testSpeedLabelArgumentAndClamping() {
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(TTSSpeed.label(1.0, locale: english), "1.0×")
        XCTAssertEqual(TTSSpeed.label(1.25, locale: english), "1.25×")
        XCTAssertEqual(TTSSpeed.label(0.5, locale: english), "0.5×")
        XCTAssertEqual(TTSSpeed.label(1.5, locale: Locale(identifier: "fr_FR")), "1,5×")
        XCTAssertEqual(TTSSpeed.argument(1.25), "1.25")
        XCTAssertEqual(TTSSpeed.argument(9), "2.00")
        XCTAssertEqual(TTSSpeed.clamped(.nan), 1.0)
        XCTAssertEqual(TTSSpeed.clamped(0.1), 0.5)
        XCTAssertEqual(TTSSpeed.snapped(1.12), 1.1, accuracy: 0.0001)
        XCTAssertEqual(TTSSpeed.snapped(1.13), 1.15, accuracy: 0.0001)
        XCTAssertTrue(TTSSpeed.isNormal(1.0))
        XCTAssertFalse(TTSSpeed.isNormal(1.05))
    }

    func testKokoroArgumentsStayUnchangedWithoutVoiceOrSpeed() {
        XCTAssertEqual(Services.kokoroSpeakArguments(script: "speak.sh", config: "c.json", voice: nil, speed: 1.0),
                       ["speak.sh", "c.json"], "the default Speak runs the script exactly as before")
        XCTAssertEqual(Services.kokoroSpeakArguments(script: "speak.sh", config: "c.json", voice: "am_liam", speed: 1.0),
                       ["speak.sh", "c.json", "am_liam"])
        XCTAssertEqual(Services.kokoroSpeakArguments(script: "speak.sh", config: "c.json", voice: nil, speed: 1.25),
                       ["speak.sh", "c.json", "", "1.25"], "an empty voice keeps the configured one")
        XCTAssertEqual(Services.kokoroSynthArguments(script: "synth.sh", textFile: "t", output: "o", config: "c",
                                                     voice: nil, speed: 1.0),
                       ["synth.sh", "t", "o", "c", ""], "the HTTP API's call is unchanged")
        XCTAssertEqual(Services.kokoroSynthArguments(script: "synth.sh", textFile: "t", output: "o", config: "c",
                                                     voice: "bf_emma", speed: 0.75),
                       ["synth.sh", "t", "o", "c", "bf_emma", "0.75"])
    }

    func testPiperSpeedUsesItsLengthScale() throws {
        XCTAssertNil(Services.piperLengthScale(speed: 1.0, configLengthScale: 1))
        XCTAssertEqual(try XCTUnwrap(Services.piperLengthScale(speed: 2.0, configLengthScale: 1)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(Services.piperLengthScale(speed: 0.5, configLengthScale: 1.1)), 2.2, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(Services.piperLengthScale(speed: 1.25, configLengthScale: 0)), 0.8, accuracy: 0.0001,
                       "a broken configured value counts as 1")
        XCTAssertEqual(Services.piperArguments(voice: "v", voicesDirectory: "d", output: "o.wav", lengthScale: nil),
                       ["-I", "-B", "-m", "piper", "-m", "d/v.onnx", "-f", "o.wav"])
        XCTAssertEqual(Services.piperArguments(voice: "v", voicesDirectory: "d", output: "o.wav", lengthScale: 0.8).suffix(2),
                       ["--length-scale", "0.8000"])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("piper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"inference": {"noise_scale": 0.667, "length_scale": 1.2}}"#.utf8)
            .write(to: directory.appendingPathComponent("en_GB-test.onnx.json"))
        XCTAssertEqual(Services.piperConfigLengthScale(voice: "en_GB-test", voicesDirectory: directory.path), 1.2)
        XCTAssertEqual(Services.piperConfigLengthScale(voice: "missing", voicesDirectory: directory.path), 1)
    }

    func testExplicitVoicesResolveToThemselvesOrFail() {
        let catalog = FakeSettingsBackend.kokoroCatalog
        XCTAssertEqual(ReadAloudVoices.lookup("river", engine: .kokoro, kokoro: catalog, piperVoices: []),
                       .found(ResolvedReadAloudVoice(stored: "River", synthesis: "af_river")))
        XCTAssertEqual(ReadAloudVoices.lookup("Sakura", engine: .kokoro, kokoro: catalog, piperVoices: []),
                       .unavailable(reason: "Japanese needs a phonemizer this build does not include."))
        XCTAssertEqual(ReadAloudVoices.lookup("", engine: .kokoro, kokoro: catalog, piperVoices: []), .unknown,
                       "an explicit empty voice is not the default")
        XCTAssertEqual(ReadAloudVoices.lookup("Nobody", engine: .kokoro, kokoro: catalog, piperVoices: []), .unknown)
        XCTAssertEqual(ReadAloudVoices.lookup("EN_us-ljspeech-HIGH", engine: .piper, kokoro: catalog,
                                              piperVoices: ["en_US-ljspeech-high"]),
                       .found(ResolvedReadAloudVoice(stored: "en_US-ljspeech-high", synthesis: "en_US-ljspeech-high")))
        XCTAssertEqual(ReadAloudVoices.lookup("River", engine: .piper, kokoro: catalog, piperVoices: ["en_US-ljspeech-high"]),
                       .unknown)
    }

    func testDeviceMatchingRules() {
        let devices = [Services.AudioDeviceOption(uid: "A1", name: "Mic"), .init(uid: "B2", name: "mic"),
                       .init(uid: "C3", name: "Yeti")]
        XCTAssertEqual(DeviceMatch.resolve("system", devices: devices, saved: ""), .automatic)
        XCTAssertEqual(DeviceMatch.resolve("", devices: devices, saved: "A1"), .automatic)
        XCTAssertEqual(DeviceMatch.resolve("b2", devices: devices, saved: ""), .device(uid: "B2"))
        XCTAssertEqual(DeviceMatch.resolve("Mic", devices: devices, saved: ""), .device(uid: "A1"), "exact name first")
        XCTAssertEqual(DeviceMatch.resolve("MIC", devices: devices, saved: ""), .ambiguous)
        XCTAssertEqual(DeviceMatch.resolve("yeti", devices: devices, saved: ""), .device(uid: "C3"))
        XCTAssertEqual(DeviceMatch.resolve("Gone", devices: devices, saved: "Gone"), .device(uid: "Gone"))
        XCTAssertEqual(DeviceMatch.resolve("Other", devices: devices, saved: "Gone"), DeviceMatch.none)
    }
}

// MARK: - Fake backend

/// Records what the registry changed, in place of the live app.
final class FakeSettingsBackend: SettingsBackend {
    var calls: [String] = []

    static let voices: [KokoroVoice] = [
        KokoroVoice(id: "bf_emma", name: "Emma", locale: "en-GB", lang: "en-gb", group: "British English",
                    gender: "female", served: true, unavailableReason: nil),
        KokoroVoice(id: "af_river", name: "River", locale: "en-US", lang: "en-us", group: "American English",
                    gender: "female", served: true, unavailableReason: nil),
        KokoroVoice(id: "am_liam", name: "Liam", locale: "en-US", lang: "en-us", group: "American English",
                    gender: "male", served: true, unavailableReason: nil),
        KokoroVoice(id: "jf_sakura", name: "Sakura", locale: "ja-JP", lang: "ja", group: "Japanese",
                    gender: "female", served: false,
                    unavailableReason: "Japanese needs a phonemizer this build does not include."),
    ]

    static let kokoroCatalog: (String) -> KokoroVoiceCatalog.Resolution = { wanted in
        guard let voice = voices.first(where: { $0.name.lowercased() == wanted.lowercased() })
                ?? voices.first(where: { $0.id == wanted.lowercased() }) else { return .unknown(wanted) }
        return voice.served ? .resolved(voice) : .unavailable(voice, reason: voice.unavailableReason ?? "")
    }

    // Text to Speech
    var ttsEngine: TTSEngine = .kokoro
    var availableTTSEngines: [TTSEngine] = [.kokoro]
    var ttsVoice = "Emma"
    var ttsSpeed = 1.0 { didSet { calls.append("speed \(ttsSpeed)") } }
    var piperVoices = ["en_US-ljspeech-high"]

    func settingsSelectEngine(_ engine: TTSEngine) {
        calls.append("engine \(engine.wireName)")
        ttsEngine = engine
        if !settingsVoices(for: engine).contains(ttsVoice) { setVoice(settingsDefaultVoice(for: engine)) }
    }

    func settingsVoices(for engine: TTSEngine) -> [String] {
        engine == .kokoro ? Self.voices.filter(\.served).map(\.name) : piperVoices
    }

    func settingsDefaultVoice(for engine: TTSEngine) -> String {
        engine == .kokoro ? "River" : "en_US-ljspeech-high"
    }

    func settingsLookupVoice(_ raw: String, engine: TTSEngine) -> ReadAloudVoiceLookup {
        ReadAloudVoices.lookup(raw, engine: engine, kokoro: Self.kokoroCatalog, piperVoices: piperVoices)
    }

    func setVoice(_ name: String) {
        calls.append("voice \(name)")
        ttsVoice = name
    }

    // Speech to Text
    var sttModel: STTModel = .largeV3
    var availableSTTModels: [STTModel] = [.largeV3]
    var sttState: STTState = .idle
    var selectError: Error?
    var sttLanguage = DictationLanguages.defaultCode
    var dictationChimeEnabled = true { didSet { calls.append("chime \(dictationChimeEnabled)") } }
    var verifyBeforeInsert = true
    var autoCopyTranscripts = false

    func selectSTTModel(_ raw: String) throws {
        if let selectError { throw selectError }
        calls.append("model \(raw)")
        sttModel = STTModel(rawValue: raw)
    }

    func setSTTLanguage(_ language: String) {
        calls.append("language \(language)")
        sttLanguage = language
    }

    // Macros
    var macroBindings = MacroBindings.defaults
    var macroRegistration: [MacroSlot: MacroRegistration] = [:]

    /// Special keys whose mapping the app would write without it landing.
    var specialKeyWritesFail: Set<SpecialKey> = []

    /// Special keys whose removal a keyboard would keep (#19).
    var specialKeyRemovalsKept: Set<SpecialKey> = []
    var specialKeysLeftMapped: [SpecialKey: MacroSlot] = [:]

    func setMacroShortcut(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage? {
        calls.append("shortcut \(slot.action.rawValue)[\(slot.index)]")
        if let key = shortcut?.special, specialKeyWritesFail.contains(key) {
            return .problem(.unavailable, shown: key.titleKey, usedBy: nil)
        }
        let before = macroBindings
        macroBindings.set(shortcut, for: slot)
        let stillMapped = SpecialKey.allCases.filter {
            specialKeyRemovalsKept.contains($0) && !macroBindings.specialKeys.contains($0)
                && (before.specialKeys.contains($0) || specialKeysLeftMapped[$0] != nil)
        }
        // A failed write returned above, so every assigned key landed.
        specialKeysLeftMapped = macroBindings.specialKeysLeftMapped(specialKeysLeftMapped, before: before,
                                                                    stillMapped: stillMapped,
                                                                    mapped: Set(macroBindings.specialKeys))
        return nil
    }

    /// Special keys that cannot be mapped, as the app's key mapping would say.
    var specialKeyProblems: [SpecialKey: SpecialKeyProblem] = [:]

    func macroShortcutRefusal(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage? {
        macroBindings.specialKeyRefusal(shortcut, for: slot) { [specialKeyProblems] _ in
            SpecialKeyMappingPlan(problems: specialKeyProblems)
        }
    }

    // Audio devices
    var inputDeviceUID = ""
    var outputDeviceUID = ""
    var inputs = [Services.AudioDeviceOption(uid: "BuiltInMic", name: "MacBook Pro Microphone"),
                  .init(uid: "USB-1", name: "Yeti")]
    var outputs = [Services.AudioDeviceOption(uid: "BuiltInSpeakers", name: "MacBook Pro Speakers"),
                   .init(uid: "DisplaySpeakers", name: "Studio Display")]

    func settingsDevices(input: Bool) -> [Services.AudioDeviceOption] { input ? inputs : outputs }
    func settingsDefaultDeviceUID(input: Bool) -> String? { input ? "BuiltInMic" : "BuiltInSpeakers" }

    // Interface
    var settingsVisualTheme: VisualTheme = .retro
    var settingsColouredMenuBarIcon = true
    var settingsAccentChoice: AccentChoice = .app
    var settingsCRTSweep = true
    var showInDock = false
    var showInMenuBar = true
    var appLanguage = "system"

    // Models
    var whisperLoaded = true
    var whisperDesired = true
    var kokoroLoaded = true
    var piperLoaded = false
    var whisperModelInstalled = true
    var hasCancellableDictation = false
    var settingsKokoroInstalled = true
    var piperAvailable = false

    func setModelEnabled(whisper: Bool?, kokoro: Bool?, piper: Bool?) {
        if let whisper {
            whisperDesired = whisper
            whisperLoaded = whisper && whisperModelInstalled
            calls.append("models whisper=\(whisper)")
        }
        if let kokoro { kokoroLoaded = kokoro; calls.append("models kokoro=\(kokoro)") }
        if let piper { piperLoaded = piper; calls.append("models piper=\(piper)") }
    }

    // Local API server
    var serverEnabled = false
    var serverBindScope = ServerBindScope.loopback
    var serverPort = 8788
    var requireLocalKey = false

    // Speech servers
    /// Throwaway preferences for the fake's own server store (#88), kept
    /// only in memory (`TestDefaults`, #34): the registry tests are not
    /// about persistence and must not depend on the preferences daemon.
    private let throwaway = ThrowawayDefaults.make("voicehub.fake-settings-backend") { TestDefaults(suite: $0, storage: .memory) }
    lazy var serverStore = SpeechServerSettingsStore(defaults: throwaway.defaults)
    /// Checks that nothing reached the platform's preferences, then removes
    /// the suite. Again: nothing.
    func close(file: StaticString = #filePath, line: UInt = #line) {
        throwaway.defaults.checkNothingReachedThePlatform(file: file, line: line)
        ThrowawayDefaults.remove(throwaway.suite)
    }
    deinit { ThrowawayDefaults.remove(throwaway.suite) }
    var speechServerSettings: SpeechServerSettings { serverStore.load() }
    /// Waits for the list's owner, so off the main thread (as the control
    /// handler's background route does).
    func saveSpeechServerLocation(_ location: SpeechEngineLocation) throws {
        let store = serverStore
        _ = try offMain { try SettingsRegistry.saveSpeechEngine(location, value: .string(location.rawValue), store: store) }
    }

    func setServerEnabled(_ on: Bool) {
        calls.append("server \(on)")
        serverEnabled = on
    }
}

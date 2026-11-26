import Foundation

// Speech servers (issues #52, #80): the app's entry points (dictation
// hotkey, recording, `voice-hub speak`, the local API's /tts) used to refuse
// work unless this Mac had the model. With the speech servers selected the
// question splits in two:
//
// - "can a server request be made?" — the engine is on, the request is valid;
// - "is the backup installed here?" — only matters if every server then fails.
//
// Engine-off refusals and strict model/voice validation stay as they were.
// These are plain decisions so each case is tested.

enum ServerEntryGates {
    /// Whisper counts as usable (hotkey registered, recording allowed) when its
    /// switch is on and either a model is installed here or the speech
    /// servers are selected, which can transcribe without one.
    static func whisperUsable(switchOn: Bool, hasLocalModel: Bool, routesToServer: Bool) -> Bool {
        switchOn && (hasLocalModel || routesToServer)
    }

    /// The selected Whisper model is "available" for starting a recording:
    /// installed here, or the speech servers (which resolve the name strictly) are selected.
    static func selectedModelAvailable(installedHere: Bool, routesToServer: Bool) -> Bool {
        installedHere || routesToServer
    }

    /// Kokoro read-aloud may start: downloaded here, or the speech servers are selected.
    /// (Whether Kokoro is switched on is a separate, unchanged check.)
    static func kokoroMayStart(installedHere: Bool, routesToServer: Bool) -> Bool {
        installedHere || routesToServer
    }

    /// Piper voices a request is validated against. Piper has one voice id
    /// (`defaultVoice`). With the servers selected and that voice not downloaded
    /// here, the id is still valid (each server resolves it strictly); any other id
    /// stays unknown. Installed voices always count.
    static func piperVoicesForValidation(installed: [String], routesToServer: Bool, defaultVoice: String) -> [String] {
        guard routesToServer, !installed.contains(defaultVoice) else { return installed }
        return (installed + [defaultVoice]).sorted()
    }

    /// Whether Piper's voice and runtime are both here, for the fallback.
    static func piperBackupInstalled(voiceInstalled: Bool, runtimeInstalled: Bool) -> Bool {
        voiceInstalled && runtimeInstalled
    }

    /// Why Speak / Speak Selection cannot start for the selected engine, or
    /// nil when it can (issue #62). `switchOn`: the engine's Settings → Models
    /// switch; `installedHere`: its model (and runtime) is on this Mac.
    ///
    /// - This Mac: unchanged. Not installed comes first (the popover's model
    ///   notice explains it), then the switch.
    /// - Speech servers: the switch still refuses. A local model is only the
    ///   backup, so without one Speak can start while a server is not known to
    ///   be down; while every server is skipped after being unreachable, there
    ///   is nothing to read with.
    static func readAloudBlock(switchOn: Bool, installedHere: Bool, gx: ServerRouteState) -> ReadAloudBlock? {
        switch gx {
        case .notSelected:
            guard installedHere else { return .notInstalled }
            return switchOn ? nil : .engineOff
        case .ready:
            return switchOn ? nil : .engineOff
        case .coolingDown:
            guard switchOn else { return .engineOff }
            return installedHere ? nil : .serverUnavailable
        }
    }

    /// Why read-aloud can't run: no speech server is available and `engine`
    /// is not installed here. Shown under a disabled Speak button, and after
    /// a request no server could do.
    static func readAloudUnavailableNotice(engine: TTSEngine) -> String {
        switch engine {
        case .kokoro:
            return L("No speech server is available and Kokoro isn't installed here. Try again when a server is back, or download Kokoro in Settings → Models.")
        case .piper:
            return L("No speech server is available and Piper isn't installed here. Try again when a server is back, or download Piper in Settings → Models.")
        }
    }
}

/// Why read-aloud is refused before it starts.
enum ReadAloudBlock: Equatable {
    /// The engine is switched off in Settings → Models.
    case engineOff
    /// This Mac is selected and the engine is not installed here.
    case notInstalled
    /// The speech servers are selected but each was just unreachable or too
    /// slow, and the engine is not installed here as the backup.
    case serverUnavailable
}

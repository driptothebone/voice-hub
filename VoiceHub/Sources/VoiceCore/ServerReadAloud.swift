import Foundation

// Speech servers (issues #52, #80): read-aloud on a speech server. One
// request is captured once (engine, voice, speed, speaker) and that snapshot
// is used for the remote request, for playing its speech, and for the
// fallback on this Mac, so a Settings change while a server works cannot
// turn a Kokoro request into Piper.
//
// The server API has no speed control, so the saved Speed is applied when the
// speech is played (docs/CLI.md: the app's read-aloud follows Settings speed).

struct ReadAloudSnapshot: Equatable {
    var engine: TTSEngine
    /// The voice for this request, as stored and as synthesized; nil = the
    /// engine's own default.
    var voice: ResolvedReadAloudVoice?
    var speed: Double
    /// The selected speaker; empty = the machine default output.
    var outputDeviceUID: String
}

/// How server speech is played: one case per output path.
enum ServerPlaybackPlan: Equatable {
    /// `afplay` arguments (default output).
    case defaultOutput(arguments: [String])
    /// The per-app device player; `rate` is nil at normal speed.
    case selectedDevice(rate: Double?)
}

enum ServerReadAloud {
    static func playbackPlan(path: String, speed: Double, outputDeviceUID: String) -> ServerPlaybackPlan {
        let rate = TTSSpeed.isNormal(speed) ? nil : TTSSpeed.clamped(speed)
        if !outputDeviceUID.isEmpty { return .selectedDevice(rate: rate) }
        guard let rate else { return .defaultOutput(arguments: [path]) }
        // `-q 1`: high-quality rate scaling (keeps the pitch).
        return .defaultOutput(arguments: ["-r", TTSSpeed.argument(rate), "-q", "1", path])
    }

    /// What to do with the servers' answer.
    enum Action: Equatable {
        case play(Data, ReadAloudSnapshot)
        case readLocally(ReadAloudSnapshot)
        /// No server did it and this Mac has no backup for the engine.
        case backupMissing(ReadAloudSnapshot)
        case cancelled
    }

    /// Runs one request: `synthesize` asks the servers for the snapshot's engine and
    /// voice (it may block, and Settings may change meanwhile); the answer is
    /// handled with that same snapshot.
    static func run(snapshot: ReadAloudSnapshot,
                    synthesize: (ReadAloudSnapshot) -> ServerAttempt<Data>,
                    backupInstalled: (ReadAloudSnapshot) -> Bool) -> Action {
        switch synthesize(snapshot) {
        case .done(let wav): return .play(wav, snapshot)
        case .cancelled: return .cancelled
        case .useThisMac:
            return backupInstalled(snapshot) ? .readLocally(snapshot) : .backupMissing(snapshot)
        }
    }
}

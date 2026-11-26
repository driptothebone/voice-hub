import Foundation

/// How long one remote job may take on one server before the next one (or
/// this Mac) does it instead. Shared with the server's Whisper retry gate.
struct ServerRoutingBudget: Equatable {
    var sttBase: TimeInterval = 15
    /// Extra seconds per second of audio.
    var sttPerAudioSecond: TimeInterval = 0.5
    /// The Mac's own transcription deadline is 10 minutes; never wait longer.
    var sttMaximum: TimeInterval = 600
    var ttsBase: TimeInterval = 15
    var ttsPerCharacter: TimeInterval = 0.02
    var ttsMaximum: TimeInterval = 300
    /// How long a server is skipped after it was unreachable or too slow.
    var cooldown: TimeInterval = 30

    static let standard = ServerRoutingBudget()

    /// Normalized recordings are 16 kHz mono 16-bit WAV: 32,000 bytes a second.
    static let whisperWavBytesPerSecond = 32_000.0

    func transcription(audioBytes: Int) -> TimeInterval {
        let seconds = max(0, Double(audioBytes - 44)) / Self.whisperWavBytesPerSecond
        return min(sttMaximum, sttBase + seconds * sttPerAudioSecond)
    }

    func synthesis(characters: Int) -> TimeInterval {
        min(ttsMaximum, ttsBase + Double(max(0, characters)) * ttsPerCharacter)
    }
}

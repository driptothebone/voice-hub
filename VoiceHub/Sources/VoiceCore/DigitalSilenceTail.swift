import AVFoundation

/// Remove only a suffix of exact digital zero, never low-volume speech/noise or
/// internal pauses. Long zero tails can make Whisper invent an extra ending.
/// One second of trailing zero is retained as decoder context; a synthetic
/// large-v3 regression decoded it correctly where a 30-second tail hallucinated.
/// This is not VAD: any nonzero sample, in any channel, protects the entire prefix.
enum DigitalSilenceTail {
    static func writeTrimmedCopy(input: URL, output: URL) throws -> Bool {
        let source = try AVAudioFile(forReading: input, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = source.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0,
              format.sampleRate <= Double(UInt32.max), source.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768)
        else { return false }
        let padding = AVAudioFramePosition(format.sampleRate.rounded(.up))
        var position: AVAudioFramePosition = 0
        var lastNonzero: AVAudioFramePosition?
        while position < source.length {
            let count = AVAudioFrameCount(min(source.length - position, AVAudioFramePosition(buffer.frameCapacity)))
            try source.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for frame in stride(from: Int(buffer.frameLength) - 1, through: 0, by: -1) {
                if (0..<Int(format.channelCount)).contains(where: { channels[$0][frame] != 0 }) {
                    lastNonzero = position + AVAudioFramePosition(frame)
                    break
                }
            }
            position += AVAudioFramePosition(buffer.frameLength)
        }
        // All-zero input remains the responsibility of the existing silence
        // guard. A failure here must never turn into an empty transcript.
        guard let lastNonzero, source.length - lastNonzero - 1 > padding else { return false }
        let retainedFrames = lastNonzero + 1 + padding
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: output) } }
        // Drain autoreleased AVAudioFile objects before the caller opens the
        // WAV: its length/header must be finalized, including mono output.
        try autoreleasepool {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let destination = try AVAudioFile(forWriting: output, settings: settings,
                                              commonFormat: .pcmFormatFloat32, interleaved: false)
            source.framePosition = 0
            var remaining = retainedFrames
            while remaining > 0 {
                let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
                try source.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
                try destination.write(from: buffer)
                remaining -= AVAudioFramePosition(buffer.frameLength)
            }
        }
        completed = true
        return true
    }
}

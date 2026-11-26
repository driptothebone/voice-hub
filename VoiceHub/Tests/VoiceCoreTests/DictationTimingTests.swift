import AVFoundation
import XCTest
@testable import VoiceCore

/// The diagnostics log must make per-job timing unambiguous: every
/// `transcribe:` line names its job, and the `transcribed` line carries that
/// job's own wall time and audio length (pairing neighbouring lines by guess
/// once reported dictations taking hours that never happened).
final class DictationTimingTests: XCTestCase {
    func testTranscribedLineSuffix() {
        XCTAssertEqual(DictationTiming(seconds: 12.34, audioSeconds: 45.66).logText, " in 12.3s (audio 45.7s)")
        XCTAssertEqual(DictationTiming(seconds: 0.04, audioSeconds: nil).logText, " in 0.0s")
        let line = "STT job ab12cd34 transcribed 120 chars"
            + DictationTiming(seconds: 7, audioSeconds: 95).logText + "; delivering"
        XCTAssertEqual(line, "STT job ab12cd34 transcribed 120 chars in 7.0s (audio 95.0s); delivering")
    }

    func testTranscribeLinesNameTheirJob() {
        XCTAssertEqual(Services.transcribeDiagnostic("long-form path, duration=95.0s, chunking", jobTag: "ab12cd34"),
                       "transcribe: long-form path, duration=95.0s, chunking; job ab12cd34")
        XCTAssertEqual(Services.transcribeDiagnostic("short-form path, duration=4.2s", jobTag: "ab12cd34"),
                       "transcribe: short-form path, duration=4.2s; job ab12cd34")
        XCTAssertEqual(Services.transcribeDiagnostic("effectively silent input; decoder skipped", jobTag: nil),
                       "transcribe: effectively silent input; decoder skipped",
                       "the API path has no dictation job and keeps the old wording")
    }

    func testAudioFileSecondsReadsTheHeader() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vh-timing-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                       commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
            buffer.frameLength = 24_000
            try file.write(from: buffer)
        }
        XCTAssertEqual(try XCTUnwrap(Services.audioFileSeconds(url.path)), 1.5, accuracy: 0.001)
        XCTAssertNil(Services.audioFileSeconds(url.path + ".missing"))
    }
}

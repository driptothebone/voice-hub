import AVFoundation
import XCTest
#if !VOICEHUB_TAIL_STANDALONE
@testable import VoiceCore
#endif

final class DigitalSilenceTailTests: XCTestCase {
    private func check(_ channels: [[Float]], expectedFrames: Int, trimmed: Bool,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.wav")
        let output = directory.appendingPathComponent("output.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: AVAudioChannelCount(channels.count))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in channels.indices {
            for frame in channels[channel].indices { buffer.floatChannelData![channel][frame] = channels[channel][frame] }
        }
        try autoreleasepool {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let writer = try AVAudioFile(forWriting: input, settings: settings,
                                         commonFormat: .pcmFormatFloat32, interleaved: false)
            try writer.write(from: buffer)
            if #available(macOS 15.0, *) { writer.close() }
        }
        let original = try Data(contentsOf: input)
        XCTAssertEqual(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output), trimmed, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: input), original, "Source audio was modified", file: file, line: line)
        if !trimmed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), file: file, line: line)
            return
        }
        let result = try AVAudioFile(forReading: output)
        XCTAssertEqual(result.length, AVAudioFramePosition(expectedFrames), file: file, line: line)
        let actual = AVAudioPCMBuffer(pcmFormat: result.processingFormat, frameCapacity: AVAudioFrameCount(expectedFrames))!
        var offset = 0
        while offset < expectedFrames {
            try result.read(into: actual, frameCount: AVAudioFrameCount(expectedFrames - offset))
            guard actual.frameLength > 0 else { XCTFail("Unexpected end of output", file: file, line: line); return }
            for channel in channels.indices {
                for frame in 0..<Int(actual.frameLength) {
                    XCTAssertEqual(actual.floatChannelData![channel][frame], channels[channel][offset + frame], file: file, line: line)
                }
            }
            offset += Int(actual.frameLength)
        }
    }

    func testRemovesOnlyExcessDigitalSilenceAfterSpeech() throws {
        try check([[Float](repeating: 0.25, count: 16000) + [Float](repeating: 0, count: 480000)],
                  expectedFrames: 32000, trimmed: true)
    }

    func testPreservesVeryQuietSpeechAndInternalPauses() throws {
        var samples = [Float](repeating: 0, count: 400000)
        samples[0] = 0.25
        samples[350000] = 0.0000001
        try check([samples], expectedFrames: 366001, trimmed: true)
    }

    func testLastNonzeroSampleInAnyChannelIsPreserved() throws {
        var left = [Float](repeating: 0, count: 70000)
        var right = left
        left[100] = 0.25
        right[50000] = -0.0000001
        try check([left, right], expectedFrames: 66001, trimmed: true)
    }

    func testNonzeroNoiseTailIsNotTrimmed() throws {
        try check([[Float](repeating: 0.000001, count: 80000)], expectedFrames: 80000, trimmed: false)
    }

    func testAllDigitalSilenceRemainsForExistingSilenceGuard() throws {
        try check([[Float](repeating: 0, count: 80000)], expectedFrames: 80000, trimmed: false)
    }

    func testAtMostOneSecondTailIsNotTrimmed() throws {
        try check([[0.25] + [Float](repeating: 0, count: 16000)], expectedFrames: 16001, trimmed: false)
    }

    func testUnreadableInputThrowsWithoutCreatingOutput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = directory.appendingPathComponent("output.wav")
        XCTAssertThrowsError(try DigitalSilenceTail.writeTrimmedCopy(input: directory.appendingPathComponent("missing.wav"), output: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
}

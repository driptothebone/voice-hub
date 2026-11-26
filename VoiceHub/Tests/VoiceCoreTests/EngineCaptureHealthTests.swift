import AVFoundation
import XCTest
@testable import VoiceCore

/// Actual EngineRecorder callback + getters, with finite injected disk latency.
/// Synthetic PCM/WAV only: never call start(), inputNode, routing or playback.
final class EngineCaptureHealthTests: XCTestCase {
    @MainActor
    func testHealthReadsDoNotWaitForActualCallbackFileWrite() throws {
        guard let path = ProcessInfo.processInfo.environment["VOICEHUB_CAPTURE_WRITE_FIXTURE_ROOT"] else {
            throw XCTSkip("Run through check-busy-navigation.py --group capture-write")
        }
        let root = URL(fileURLWithPath: path).standardizedFileURL
        guard let scratch = ProcessInfo.processInfo.environment["TMPDIR"], root.path == URL(fileURLWithPath: scratch).standardizedFileURL.path else {
            XCTFail("PCM fixture must use only its explicit scratch root"); return
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256
        try XCTUnwrap(buffer.floatChannelData)[0].initialize(repeating: 0, count: 256)
        let capture = EngineRecorder()
        XCTAssertFalse(capture.isCapturing)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let wav = root.appendingPathComponent("synthetic-capture.wav")
        try capture.configureBufferWriteFixture(url: wav, format: format) { file, samples in
            entered.signal()
            guard release.wait(timeout: .now() + 2) == .success else {
                throw NSError(domain: "SyntheticWriterTimeout", code: 1)
            }
            try file.write(from: samples) // Real offline write, same callback path.
        }
        DispatchQueue.global(qos: .userInitiated).async {
            capture.consumeBufferWriteFixture(buffer)
            finished.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { release.signal() }
        let start = ProcessInfo.processInfo.systemUptime
        let failedWhileWriting = capture.hasFailed
        let framesWhileWriting = capture.capturedFrames
        let readSeconds = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(readSeconds, 0.1, "UI health accessors must not wait on actual callback I/O")
        XCTAssertFalse(failedWhileWriting)
        XCTAssertEqual(framesWhileWriting, 0, "pending I/O must not be reported as completed progress")
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        let finalFrames = capture.capturedFrames
        XCTAssertEqual(finalFrames, Int64(buffer.frameLength))
        XCTAssertFalse(capture.hasFailed)
        capture.stop()
        let finalized = try AVAudioFile(forReading: wav)
        XCTAssertEqual(finalized.length, Int64(buffer.frameLength), "stop must finalize the real WAV without losing progress")
        XCTAssertFalse(capture.isCapturing)

        let failing = EngineRecorder()
        try failing.configureBufferWriteFixture(url: root.appendingPathComponent("synthetic-failed.wav"), format: format) { _, _ in
            throw NSError(domain: "SyntheticWriteFailure", code: 1)
        }
        failing.consumeBufferWriteFixture(buffer)
        XCTAssertTrue(failing.hasFailed, "write errors must remain observable")
        XCTAssertEqual(failing.capturedFrames, 0, "a failed write cannot count as recorded audio")
        failing.stop()
        XCTAssertFalse(failing.isCapturing)
        let result: [String: Any] = [
            "scope": "actual EngineRecorder callback/status getters with injected slow/failing offline AVAudioFile writes; engine never started; not hardware incident",
            "health_read_seconds": readSeconds, "frames_during_write": framesWhileWriting,
            "frames_after_write": finalFrames, "finalized_wav_frames": finalized.length,
            "write_failure_observed": failing.hasFailed, "failed_write_frames": failing.capturedFrames,
            "engine_started": capture.isCapturing || failing.isCapturing,
            "responsive": readSeconds < 0.1 && framesWhileWriting == 0
        ]
        try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
            .write(to: root.appendingPathComponent("capture-write.json"))
    }
}

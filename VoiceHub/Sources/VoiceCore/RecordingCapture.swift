import AVFoundation
import Foundation

/// Hardware boundary. Health never depends on amplitude: silence is valid audio.
protocol RecordingCapture: AnyObject {
    func start(deviceID: UInt32, to url: URL) -> Bool
    func stop()
    var isCapturing: Bool { get }
    var capturedFrames: Int64 { get }
    var hasFailed: Bool { get }
    var isMeteringEnabled: Bool { get set }
    func updateMeters()
    func averagePower(forChannel channel: Int) -> Float
}

extension RecordingCapture {
    var isMeteringEnabled: Bool { get { false } set {} }
    func updateMeters() {}
    func averagePower(forChannel channel: Int) -> Float { -160 }
}

/// Owns the delegate for the lifetime of one recording (never reused).
final class DefaultRecordingCapture: NSObject, RecordingCapture, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    private var url: URL?
    private var finalizedFrames: Int64?
    private let healthLock = NSLock()
    private var failed = false
    var hasFailed: Bool { healthLock.lock(); defer { healthLock.unlock() }; return failed }
    private func markFailed() { healthLock.lock(); failed = true; healthLock.unlock() }
    var isCapturing: Bool { recorder?.isRecording == true }
    var capturedFrames: Int64 {
        if let finalizedFrames { return finalizedFrames }
        guard let url,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        else { return 0 }
        // Disk progress plus capture time, never microphone amplitude. The exact
        // frame count is read from the finalized WAV at stop, not a guessed header.
        return min(Int64((recorder?.currentTime ?? 0) * 16000), size.int64Value / 2)
    }
    var isMeteringEnabled: Bool {
        get { recorder?.isMeteringEnabled == true }
        set { recorder?.isMeteringEnabled = newValue }
    }
    func updateMeters() { recorder?.updateMeters() }
    func averagePower(forChannel channel: Int) -> Float { recorder?.averagePower(forChannel: channel) ?? -160 }
    func start(deviceID: UInt32, to url: URL) -> Bool {
        self.url = url
        do {
            recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false,
            ])
            recorder?.delegate = self
            recorder?.prepareToRecord()
            return recorder?.record() == true
        } catch { markFailed(); return false }
    }
    func stop() {
        recorder?.stop()
        if let url, let file = try? AVAudioFile(forReading: url) {
            finalizedFrames = file.length
            if file.length == 0 { markFailed() }
        } else {
            finalizedFrames = 0
            markFailed()
        }
    }
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) { markFailed() }
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if !flag { markFailed() }
    }
}

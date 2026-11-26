import AVFoundation
import CoreAudio
import Foundation

// Per-app audio device routing via CoreAudio AUHAL. Binds ONE AVAudioEngine's
// stream to a specific device using `kAudioOutputUnitProperty_CurrentDevice`
// WITHOUT touching the macOS system default — the same mechanism AudioKit/DAWs
// use. A single AVAudioEngine couples its input + output to one device, so we
// keep capture and playback in SEPARATE engines (input-only / output-only); an
// output-only device works because the playback engine never engages inputNode.

/// Records from a SPECIFIC input device to a WAV at the device's native format.
/// Caller resamples to 16 kHz mono afterwards (Services.normalizeToWhisperWav).
final class EngineRecorder: RecordingCapture {
    var isCapturing: Bool { engine.isRunning }
    private let healthLock = NSLock()
    // File I/O/finalization must never hold the UI health snapshot lock.
    // Lock order is file -> health; health readers never acquire fileLock.
    private let fileLock = NSLock()
    private var writtenFrames: Int64 = 0
    private var writeFailed = false
    var capturedFrames: Int64 { healthLock.lock(); defer { healthLock.unlock() }; return writtenFrames }
    var hasFailed: Bool { healthLock.lock(); defer { healthLock.unlock() }; return writeFailed }
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var tapped = false
    var levelMonitor: MicLevelMonitor?

    #if DEBUG
    private var fixtureWriter: ((AVAudioFile, AVAudioPCMBuffer) throws -> Void)?
    /// Offline PCM only: no engine start, inputNode, device bind or capture.
    func configureBufferWriteFixture(url: URL, format: AVAudioFormat,
                                     writer: ((AVAudioFile, AVAudioPCMBuffer) throws -> Void)? = nil) throws {
        precondition(!engine.isRunning && !tapped)
        replaceCaptureFile(try AVAudioFile(forWriting: url, settings: format.settings))
        fixtureWriter = writer
    }
    func consumeBufferWriteFixture(_ buffer: AVAudioPCMBuffer) { consumeRecordedBuffer(buffer) }
    #endif

    /// Start capturing from `deviceID` into `url`. Returns false on any failure.
    func start(deviceID: AudioDeviceID, to url: URL) -> Bool {
        let input = engine.inputNode
        guard let au = input.audioUnit else { return false }

        // Route this engine's input to the chosen device (per-app only).
        var dev = deviceID
        let err = AudioUnitSetProperty(
            au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { return false }

        // Read the tap format AFTER binding the device (it can change with it).
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return false }

        do {
            try? FileManager.default.removeItem(at: url)
            replaceCaptureFile(try AVAudioFile(forWriting: url, settings: format.settings))
        } catch { return false }

        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.consumeRecordedBuffer(buffer)
        }
        tapped = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0); tapped = false; replaceCaptureFile(nil)
            return false
        }
        return true
    }

    /// Shared by the real tap and the offline writer fixture.
    private func consumeRecordedBuffer(_ buffer: AVAudioPCMBuffer) {
        fileLock.lock()
        do {
            guard let file else { fileLock.unlock(); return }
            #if DEBUG
            if let fixtureWriter { try fixtureWriter(file, buffer) }
            else { try file.write(from: buffer) }
            #else
            try file.write(from: buffer)
            #endif
            healthLock.lock()
            writtenFrames += Int64(buffer.frameLength)
            healthLock.unlock()
            fileLock.unlock()
            levelMonitor?.consume(buffer)
        } catch {
            healthLock.lock()
            writeFailed = true
            healthLock.unlock()
            fileLock.unlock()
        }
    }

    private func replaceCaptureFile(_ replacement: AVAudioFile?) {
        fileLock.lock()
        file = replacement
        fileLock.unlock()
    }

    func stop() {
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if engine.isRunning { engine.stop() }
        replaceCaptureFile(nil) // finalizes the WAV header after pending writes
    }
}

/// Plays a WAV file to a SPECIFIC output device (per-app, not the system default).
final class EnginePlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var onDone: (() -> Void)?
    private var finished = false

    /// Play `url` on `deviceID`. `onDone` is called on main when playback ends or
    /// is stopped. Returns false if it couldn't start (caller resets state).
    /// `rate` (not nil) plays faster or slower with the pitch kept; nil is normal speed.
    func play(url: URL, deviceID: AudioDeviceID, rate: Double? = nil, onDone: @escaping () -> Void) -> Bool {
        self.onDone = onDone
        engine.attach(player)

        // Bind OUTPUT to the chosen device. Never touch inputNode → output-only
        // devices (speakers/monitors with no mic) are fine.
        guard let au = engine.outputNode.audioUnit else { return false }
        var dev = deviceID
        let err = AudioUnitSetProperty(
            au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { return false }

        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { return false }
        if let rate {
            let timePitch = AVAudioUnitTimePitch()
            timePitch.rate = Float(rate)
            engine.attach(timePitch)
            engine.connect(player, to: timePitch, format: file.processingFormat)
            engine.connect(timePitch, to: engine.mainMixerNode, format: file.processingFormat)
        } else {
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        }
        engine.prepare()
        do { try engine.start() } catch { return false }

        player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.finish() }
        }
        player.play()
        return true
    }

    func stop() { finish() }

    /// Pause or resume; returns true when now paused.
    @discardableResult
    func togglePause() -> Bool {
        guard !finished else { return false }
        if player.isPlaying { player.pause(); return true }
        player.play()
        return false
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        if engine.isRunning { player.stop(); engine.stop() }
        let cb = onDone; onDone = nil
        cb?()
    }
}

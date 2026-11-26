import AVFoundation
import Foundation

/// Pure signal shaping; never changes the captured samples.
enum AudioLevel {
    static func measure<S: Collection>(_ samples: S) -> (rms: Float, peak: Float) where S.Element == Float {
        guard !samples.isEmpty else { return (0, 0) }
        var sum: Float = 0
        var peak: Float = 0
        for sample in samples {
            sum += sample * sample
            peak = max(peak, abs(sample))
        }
        return (sqrt(sum / Float(samples.count)), peak)
    }

    static func rms(_ samples: [Float]) -> Float { measure(samples).rms }

    /// Display span in dBFS. History: round 4 (owner: "react slightly more to
    /// the voice") widened the old -40...-3 dB span because a quiet mic's
    /// speech (-45 dB and below) read zero. 1.6.34 (owner: "normal speaking
    /// voice pins it at ~98%"): the pinning came from the auto-gain, which
    /// scaled every recent peak to full; the span now ends near full scale
    /// and the curve is > 1, so normal speech (about -30...-18 dB) sits around
    /// 40–60% and only loud speech nears the top. Below -52 dB is room noise
    /// and stays dark whatever the gain.
    static let floorDB: Float = -52
    static let ceilingDB: Float = -2
    /// > 1 keeps the middle of the span (normal speech) mid-meter.
    static let curve: Float = 1.25

    /// The level the meter reads, in dBFS: RMS mixed with a little peak
    /// presence (speech needs some transient life). Silence is -160.
    static func decibels(rms: Float, peak: Float) -> Float {
        let amplitude = max(0, min(1, rms * 0.8 + peak * 0.2))
        guard amplitude > 0, amplitude.isFinite else { return -160 }
        return 20 * log10(amplitude)
    }

    /// Maps a level in dBFS onto 0...1 (dark below `floorDB`).
    static func normalized(db: Float) -> Float {
        guard db.isFinite, db >= floorDB else { return 0 }
        let linear = max(0, min(1, (db - floorDB) / (ceilingDB - floorDB)))
        return pow(linear, curve)
    }

    static func normalized(rms: Float, peak: Float) -> Float {
        normalized(db: decibels(rms: rms, peak: peak))
    }

    /// Gentle automatic gain, in dB, for quiet microphones only: when the
    /// loudest recent level is below `targetDB` the signal is lifted toward
    /// it (at most `maxBoostDB`), so a quiet mic's speech still moves the
    /// meter clearly. It never turns a loud mic down, so loud speech still
    /// reads loud (the old gain scaled every recent peak to full scale, which
    /// is what pinned normal speech). Room noise below `floorDB` stays dark.
    struct AutoGain: Equatable {
        /// Where a quiet voice's peaks are lifted to (about mid-meter).
        static let targetDB: Float = -24
        static let maxBoostDB: Float = 14
        /// Per 50 ms update: the reference falls 2 dB a second after the voice drops.
        static let decayDB: Float = 0.1
        /// Starts at full boost so a quiet mic shows from its first word; a
        /// normal voice resets it on the same update.
        private(set) var referenceDB: Float = targetDB - maxBoostDB

        var boostDB: Float { min(Self.maxBoostDB, max(0, Self.targetDB - referenceDB)) }

        mutating func apply(db: Float) -> Float {
            guard db.isFinite else { return 0 }
            let relaxed = max(Self.targetDB - Self.maxBoostDB, referenceDB - Self.decayDB)
            referenceDB = db >= AudioLevel.floorDB ? max(db, relaxed) : relaxed
            guard db >= AudioLevel.floorDB else { return 0 }
            return AudioLevel.normalized(db: db + boostDB)
        }
    }

    static func smoothed(previous: Float, target: Float) -> Float {
        previous + (target - previous) * (target > previous ? 0.7 : 0.18)
    }

    /// One meter's signal path: gain, then attack/decay smoothing. Fed every
    /// 50 ms by `MicLevelMonitor`; pure, so tests drive it with dB levels.
    struct Meter: Equatable {
        private(set) var gain = AutoGain()
        private(set) var level: Float = 0

        mutating func ingest(db: Float) -> Float {
            level = AudioLevel.smoothed(previous: level, target: gain.apply(db: db))
            return level
        }

        mutating func ingest(rms: Float, peak: Float) -> Float {
            ingest(db: AudioLevel.decibels(rms: rms, peak: peak))
        }

        /// Where a steady level settles (RenderCheck's "recording at -24 dB").
        static func settled(db: Float, updates: Int = 60) -> Float {
            var meter = Meter()
            var value: Float = 0
            for _ in 0..<updates { value = meter.ingest(db: db) }
            return value
        }
    }
}

/// Shared by the selected-device tap and the default AVAudioRecorder meter.
/// Guarding the audio callback prevents work while the Retro console is hidden.
final class MicLevelMonitor {
    private let lock = NSLock()
    private var enabled = false
    private var meter = AudioLevel.Meter()
    private var lastPublish: TimeInterval = 0
    var onLevel: ((Float) -> Void)?  // invoked on main

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        meter = AudioLevel.Meter()
        lastPublish = 0
        lock.unlock()
    }

    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let active = enabled
        lock.unlock()
        guard active, let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let count = Int(buffer.format.channelCount)
        guard frames > 0, count > 0 else { return }
        var sum: Float = 0
        var peak: Float = 0
        for channel in 0..<count {
            let samples = UnsafeBufferPointer(start: channels[channel], count: frames)
            let measured = AudioLevel.measure(samples)
            sum += measured.rms * measured.rms
            peak = max(peak, measured.peak)
        }
        ingest(rms: sqrt(sum / Float(count)), peak: peak)
    }

    /// AVAudioRecorder's `averagePower`, already in dBFS.
    func consume(decibels: Float) {
        ingest(db: decibels)
    }

    private func ingest(rms: Float, peak: Float) {
        ingest(db: AudioLevel.decibels(rms: rms, peak: peak))
    }

    private func ingest(db: Float) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPublish >= 0.05 else { lock.unlock(); return }
        lastPublish = now
        let current = meter.ingest(db: db)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.enabled
            self.lock.unlock()
            if active { self.onLevel?(current) }
        }
    }
}

/// Which surfaces (menu-bar popover, Dock window) currently show a Retro meter.
/// Each surface reports independently, so hiding one never mutes another.
struct MeterSurfaces {
    private var visible: Set<String> = []
    var anyVisible: Bool { !visible.isEmpty }
    mutating func set(_ isVisible: Bool, surface: String) {
        if isVisible { visible.insert(surface) } else { visible.remove(surface) }
    }
}

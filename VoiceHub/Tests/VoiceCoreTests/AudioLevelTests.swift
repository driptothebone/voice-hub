import XCTest
@testable import VoiceCore

final class AudioLevelTests: XCTestCase {
    func testSilenceMapsToZero() {
        XCTAssertEqual(AudioLevel.rms([Float](repeating: 0, count: 256)), 0)
        XCTAssertEqual(AudioLevel.normalized(rms: 0, peak: 0), 0)
    }

    func testFullScaleSineMapsNearOne() {
        let samples = (0..<256).map { Float(sin(Double($0) * 2 * .pi / 32)) }
        let rms = AudioLevel.rms(samples)
        XCTAssertEqual(rms, 0.707, accuracy: 0.01)
        XCTAssertGreaterThan(AudioLevel.normalized(rms: rms, peak: 1), 0.95)
    }

    func testPeakMeasurementIsIndependentOfRMS() {
        let measured = AudioLevel.measure([Float(0), 0.5, -1, 0.5])
        XCTAssertEqual(measured.peak, 1)
        XCTAssertEqual(measured.rms, sqrt(0.375), accuracy: 0.001)
    }

    func testAttackAndDecay() {
        let rising = AudioLevel.smoothed(previous: 0, target: 1)
        let falling = AudioLevel.smoothed(previous: rising, target: 0)
        XCTAssertGreaterThan(rising, 0.5)
        XCTAssertGreaterThan(falling, 0)
        XCTAssertLessThan(falling, rising)
    }

    // MARK: Sensitivity (1.6.34: "normal speaking voice pins it at ~98%")

    /// Levels as AVAudioRecorder's `averagePower` reports them (dBFS), 50 ms
    /// apart. Normal speech at arm's length from a Mac mic: syllables around
    /// -30...-20 dB with short gaps; loud speech: -10...-3 dB; a quiet mic's
    /// speech: -48...-40 dB; room noise below -52 dB.
    private let normalSpeech: [Float] = [-24, -21, -27, -30, -22, -20, -26, -33, -45, -48,
                                         -23, -20, -25, -29, -21, -24, -31, -46, -50, -22]
    private let loudSpeech: [Float] = [-6, -4, -8, -10, -5, -3, -7, -9, -20, -6, -4, -5]
    private let quietMicSpeech: [Float] = [-44, -42, -46, -48, -43, -41, -45, -51, -44, -42]

    private func run(_ levels: [Float], repeats: Int = 6) -> [Float] {
        var meter = AudioLevel.Meter()
        var out: [Float] = []
        for _ in 0..<repeats { for db in levels { out.append(meter.ingest(db: db)) } }
        return Array(out.suffix(levels.count))   // after warm-up
    }

    private func voicedMean(_ levels: [Float], _ shown: [Float], above floor: Float) -> Float {
        let voiced = zip(levels, shown).filter { $0.0 >= floor }.map(\.1)
        return voiced.reduce(0, +) / Float(voiced.count)
    }

    func testNormalSpeechSitsMidMeter() {
        let shown = run(normalSpeech)
        let mean = voicedMean(normalSpeech, shown, above: -35)
        XCTAssertGreaterThanOrEqual(mean, 0.4, "normal speech \(mean)")
        XCTAssertLessThanOrEqual(mean, 0.6, "normal speech \(mean)")
        XCTAssertLessThan(shown.max()!, 0.75, "normal speech never pins the meter (it read ~98% before 1.6.34)")
        for db: Float in [-34, -30, -26, -22, -20] {
            let settled = AudioLevel.Meter.settled(db: db)
            XCTAssertTrue((0.4...0.6).contains(settled), "steady \(db) dB reads \(settled)")
        }
    }

    func testOnlyLoudSpeechNearsFull() {
        let shown = run(loudSpeech)
        XCTAssertGreaterThan(shown.max()!, 0.9, "loud speech nears full")
        XCTAssertGreaterThan(voicedMean(loudSpeech, shown, above: -12), 0.75)
        XCTAssertGreaterThanOrEqual(AudioLevel.Meter.settled(db: -6), 0.88)
        XCTAssertGreaterThanOrEqual(AudioLevel.Meter.settled(db: -1), 0.99)
        XCTAssertLessThan(AudioLevel.Meter.settled(db: -14), 0.8)
    }

    /// Round 4's fix must hold: a quiet mic's speech moves the meter clearly.
    func testQuietMicStaysVisible() {
        let shown = run(quietMicSpeech)
        XCTAssertGreaterThan(voicedMean(quietMicSpeech, shown, above: -50), 0.3)
        XCTAssertGreaterThan(AudioLevel.Meter.settled(db: -40), 0.3, "-40 dB speech (read 0 before round 4)")
        XCTAssertGreaterThan(AudioLevel.Meter.settled(db: -45), 0.3)
        var meter = AudioLevel.Meter()
        XCTAssertGreaterThan(meter.ingest(db: -44), 0.2, "visible from the first word")
    }

    func testRoomNoiseStaysDarkAndLouderIsNeverLower() {
        XCTAssertEqual(AudioLevel.Meter.settled(db: -60), 0, "room noise")
        XCTAssertEqual(AudioLevel.Meter.settled(db: -55), 0)
        XCTAssertEqual(AudioLevel.Meter.settled(db: -160), 0, "AVAudioRecorder silence")
        let ladder: [Float] = [-50, -45, -40, -30, -24, -18, -12, -6, -2]
        let settled = ladder.map { AudioLevel.Meter.settled(db: $0) }
        XCTAssertEqual(settled, settled.sorted(), "louder is never lower: \(settled)")
        let raw = ladder.map { AudioLevel.normalized(db: $0) }
        XCTAssertEqual(raw, raw.sorted())
    }

    func testAutoGainLiftsAQuietMicWithoutTurningALoudOneDown() {
        var gain = AudioLevel.AutoGain()
        XCTAssertEqual(gain.boostDB, AudioLevel.AutoGain.maxBoostDB, "starts at full boost")
        XCTAssertEqual(gain.apply(db: -42), AudioLevel.normalized(db: -42 + AudioLevel.AutoGain.maxBoostDB),
                       accuracy: 0.0001, "boost is capped")
        XCTAssertEqual(gain.apply(db: -58), 0, "noise under the floor stays dark even when boosted")

        var loud = AudioLevel.AutoGain()
        XCTAssertEqual(loud.apply(db: -10), AudioLevel.normalized(db: -10), "a normal voice resets it at once")
        XCTAssertEqual(loud.boostDB, 0)
        XCTAssertEqual(loud.apply(db: -6), AudioLevel.normalized(db: -6), "never turned down")
        XCTAssertLessThan(loud.apply(db: -26), 0.5, "right after a loud word a softer one reads softer")
        for _ in 0..<400 { _ = loud.apply(db: -40) }    // ~20 s of quieter speech (2 dB/s)
        XCTAssertEqual(loud.boostDB, AudioLevel.AutoGain.maxBoostDB, accuracy: 0.0001,
                       "the reference relaxes back toward a quiet voice")
        XCTAssertEqual(loud.apply(db: .nan), 0)
        XCTAssertEqual(loud.apply(db: -.infinity), 0)
    }

    // S59: the Dock-mode window meter never lit because only the popover
    // reported visibility, and a popover closing must not mute the window.
    func testMeterSurfacesAreIndependent() {
        var surfaces = MeterSurfaces()
        XCTAssertFalse(surfaces.anyVisible)
        surfaces.set(true, surface: "window")
        XCTAssertTrue(surfaces.anyVisible)
        surfaces.set(false, surface: "popover")
        XCTAssertTrue(surfaces.anyVisible, "closing the popover must not mute the window meter")
        surfaces.set(false, surface: "window")
        XCTAssertFalse(surfaces.anyVisible)
    }
}

import XCTest
@testable import VoiceCore

/// The playback badge is inferred from the disk signals voicehub-speak.sh
/// leaves behind. Two players exist: mpv (dev, has an IPC socket) and afplay
/// (packaged build, no socket — the state file + wav are the only truth).
/// S54 regression under test: on the afplay path the badge was stuck on
/// "Generating" for the whole playback because only the socket flipped it.
final class PlaybackPollTests: XCTestCase {

    // MARK: mpv (dev) path — socket present

    func testSocketPlaying() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: true, stateRaw: "playing", lockUp: false, wavUp: true, awaitingStart: false),
            .playing
        )
    }

    func testSocketPaused() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: true, stateRaw: "paused\n", lockUp: false, wavUp: true, awaitingStart: false),
            .paused
        )
    }

    func testSocketWithMissingStateFileDefaultsToPlaying() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: true, stateRaw: nil, lockUp: false, wavUp: false, awaitingStart: false),
            .playing
        )
    }

    // MARK: afplay (packaged) path — no socket, state file + wav

    func testAfplayPlaybackShowsPlayingNotGenerating() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: "playing\n", lockUp: false, wavUp: true, awaitingStart: false),
            .playing
        )
    }

    func testAfplayPausedShowsPaused() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: "paused", lockUp: false, wavUp: true, awaitingStart: false),
            .paused
        )
    }

    func testStaleStateFileWithoutWavDoesNotFakePlayback() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: "playing", lockUp: false, wavUp: false, awaitingStart: false),
            .idle
        )
    }

    // MARK: synthesis in progress

    func testLockOnlyIsGenerating() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: nil, lockUp: true, wavUp: false, awaitingStart: false),
            .generating
        )
    }

    func testWavWithoutStateFileIsGenerating() {
        // Window between the synth writing the wav and the script writing
        // "playing": still generating.
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: nil, lockUp: false, wavUp: true, awaitingStart: false),
            .generating
        )
    }

    // MARK: optimistic hold + idle

    func testAwaitingStartHoldsGenerating() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: nil, lockUp: false, wavUp: false, awaitingStart: true),
            .generating
        )
    }

    func testNoSignalsIsIdle() {
        XCTAssertEqual(
            PlaybackPoll.decide(socketUp: false, stateRaw: nil, lockUp: false, wavUp: false, awaitingStart: false),
            .idle
        )
    }
}

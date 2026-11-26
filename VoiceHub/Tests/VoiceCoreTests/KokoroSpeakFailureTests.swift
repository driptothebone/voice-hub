import XCTest
@testable import VoiceCore

/// The laptop spinner bug: the speak script refused (stale lock) and exited,
/// but the app ignored the exit status and kept "Generating" forever. Every
/// unsuccessful exit must now reach the UI; success and a user Stop must not.
final class KokoroSpeakFailureTests: XCTestCase {
    func testSuccessAndUserStopAreNotFailures() {
        XCTAssertNil(KokoroSpeakFailure.classify(status: 0, reason: .exit))
        XCTAssertNil(KokoroSpeakFailure.classify(status: 143, reason: .exit))
        XCTAssertNil(KokoroSpeakFailure.classify(status: 130, reason: .exit))
        XCTAssertNil(KokoroSpeakFailure.classify(status: 15, reason: .uncaughtSignal))
    }

    func testBusyLockTimeoutAndOtherExitsAreFailures() {
        XCTAssertEqual(KokoroSpeakFailure.classify(status: 75, reason: .exit), .busy)
        XCTAssertEqual(KokoroSpeakFailure.classify(status: 124, reason: .exit), .timedOut)
        XCTAssertEqual(KokoroSpeakFailure.classify(status: 1, reason: .exit), .failed(1))
    }

    func testEveryFailureHasAUserNotice() {
        for failure: KokoroSpeakFailure in [.busy, .timedOut, .launchFailed, .rejectedText, .failed(1)] {
            XCTAssertFalse(VoiceAppState.kokoroSpeakFailureNotice(failure).isEmpty)
        }
    }
}

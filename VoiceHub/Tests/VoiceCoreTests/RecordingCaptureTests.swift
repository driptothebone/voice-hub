import XCTest
@testable import VoiceCore

final class RecordingCaptureTests: XCTestCase {
    func testInputValidationSeparatesPresenceLivenessAndInputChannels() {
        for uid in ["", "chosen"] {
            for (id, alive, channels, expected) in [
                (nil as UInt32?, true, 1, nil as UInt32?),
                (0, true, 1, nil), (42, false, 1, nil),
                (42, true, 0, nil), (42, true, 1, 42),
            ] {
                var requested: String?
                let result = Services.usableRecordingInput(uid: uid,
                    resolve: { requested = $0; return id },
                    isAlive: { _ in alive }, inputChannels: { _ in channels })
                XCTAssertEqual(result, expected)
                XCTAssertEqual(requested, uid, "No fallback to a different UID")
            }
        }
    }
}

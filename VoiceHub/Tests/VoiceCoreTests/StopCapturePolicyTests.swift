import XCTest
@testable import VoiceCore

/// The S52 "stop wins" retarget: the target is re-captured when the recording
/// ends, because the stop press is the user's freshest statement of intent.
/// The start capture is only a fallback — a stop that resolves nothing must
/// never downgrade a good start capture, and "couldn't compare windows" must
/// never be reported as a target change (that would flash/log noise for apps
/// whose windows AX can't read).
final class StopCapturePolicyTests: XCTestCase {

    // MARK: - choose

    func testStopWinsWhenStopResolvedATarget() {
        XCTAssertEqual(StopCapturePolicy.choose(startPID: 100, stopPID: 200), .stop)
        XCTAssertEqual(StopCapturePolicy.choose(startPID: 100, stopPID: 100), .stop)
        XCTAssertEqual(StopCapturePolicy.choose(startPID: nil, stopPID: 200), .stop)
    }

    func testStartIsFallbackWhenStopResolvedNothing() {
        XCTAssertEqual(StopCapturePolicy.choose(startPID: 100, stopPID: nil), .start)
        XCTAssertEqual(StopCapturePolicy.choose(startPID: nil, stopPID: nil), .start)
    }

    // MARK: - changed

    func testDifferentAppIsAChange() {
        XCTAssertTrue(StopCapturePolicy.changed(startPID: 100, stopPID: 200, windowsEqual: nil))
    }

    func testSameAppDifferentWindowIsAChange() {
        XCTAssertTrue(StopCapturePolicy.changed(startPID: 100, stopPID: 100, windowsEqual: false))
    }

    func testSameAppSameWindowIsNotAChange() {
        XCTAssertFalse(StopCapturePolicy.changed(startPID: 100, stopPID: 100, windowsEqual: true))
    }

    func testSameAppUnreadableWindowsIsNotAChange() {
        // AX couldn't hand us both windows to compare — absence of evidence is
        // not a change (mirrors the delivery guard's unknown-always-delivers).
        XCTAssertFalse(StopCapturePolicy.changed(startPID: 100, stopPID: 100, windowsEqual: nil))
    }

    func testUnresolvedStopIsNeverAChange() {
        XCTAssertFalse(StopCapturePolicy.changed(startPID: 100, stopPID: nil, windowsEqual: nil))
    }

    func testGainingATargetFromNothingIsAChange() {
        XCTAssertTrue(StopCapturePolicy.changed(startPID: nil, stopPID: 200, windowsEqual: nil))
    }

    // MARK: - overlay label

    func testLabelPrefersAbbreviatedDocumentPath() {
        let home = NSHomeDirectory()
        let fp = TargetFingerprint(windowTitle: "irrelevant",
                                   document: "file://\(home)/code/my-project/",
                                   region: .unknown)
        XCTAssertEqual(TargetOverlay.targetLabel(name: "Terminal", fingerprint: fp),
                       "Terminal — ~/code/my-project")
    }

    func testLabelFallsBackToWindowTitle() {
        let fp = TargetFingerprint(windowTitle: "Alex – (20)", document: nil, region: .unknown)
        XCTAssertEqual(TargetOverlay.targetLabel(name: "Telegram", fingerprint: fp),
                       "Telegram — Alex – (20)")
    }

    func testLabelIsJustTheAppNameWhenNothingElseIsKnown() {
        XCTAssertEqual(TargetOverlay.targetLabel(name: "Brave", fingerprint: .empty), "Brave")
        // A title identical to the app name adds nothing.
        let fp = TargetFingerprint(windowTitle: "Brave", document: nil, region: .unknown)
        XCTAssertEqual(TargetOverlay.targetLabel(name: "Brave", fingerprint: fp), "Brave")
    }
}

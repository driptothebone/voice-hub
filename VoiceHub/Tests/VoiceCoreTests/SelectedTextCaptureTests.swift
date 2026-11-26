import AppKit
import XCTest
@testable import VoiceCore

final class SelectedTextCaptureTests: XCTestCase {
    private func error(_ code: Int) -> NSDictionary {
        ["NSAppleScriptErrorNumber": NSNumber(value: code),
         "NSAppleScriptErrorMessage": "Fake error; no system permissions queried"]
    }

    func testAXNotTrustedIsPermissionBlockedEvenWithoutAnAppleScriptError() {
        XCTAssertEqual(SelectedTextCaptureResult.classify(text: "", accessibilityTrusted: false,
                                                         appleScriptError: nil), .permissionBlocked(.accessibility))
    }

    func testKeystrokeError1002IsAccessibilityEvenIfAXSaysTrusted() {
        for trusted in [false, true] {
            XCTAssertEqual(SelectedTextCaptureResult.classify(text: "stale clipboard", accessibilityTrusted: trusted,
                                                             appleScriptError: error(1002)), .permissionBlocked(.accessibility))
        }
    }

    func testErrorMinus1743SpecificallyPointsToAutomationSystemEvents() {
        for trusted in [false, true] {
            XCTAssertEqual(SelectedTextCaptureResult.classify(text: "", accessibilityTrusted: trusted,
                                                             appleScriptError: error(-1743)), .permissionBlocked(.automation))
        }
    }

    func testNoSelectionAndRealSelectionAreNotPermissionErrors() {
        for text in ["", "  \n", "Selected words"] {
            XCTAssertEqual(SelectedTextCaptureResult.classify(text: text, accessibilityTrusted: true,
                                                             appleScriptError: nil), .text(text))
        }
    }

    func testUnrelatedOrMalformedScriptErrorDoesNotClaimNothingSelected() {
        for fake in [error(-1712), error(-600), [:] as NSDictionary,
                     ["NSAppleScriptErrorNumber": "not a number"] as NSDictionary] {
            XCTAssertEqual(SelectedTextCaptureResult.classify(text: "", accessibilityTrusted: true,
                                                             appleScriptError: fake), .failed)
        }
    }

    func testSystemPromptGateIsOncePerPermissionPerLaunchNotPersisted() {
        var launch = SelectionCapturePromptGate()
        XCTAssertTrue(launch.shouldPrompt(for: .accessibility))
        XCTAssertFalse(launch.shouldPrompt(for: .accessibility))
        XCTAssertTrue(launch.shouldPrompt(for: .automation))
        XCTAssertFalse(launch.shouldPrompt(for: .automation))
        var nextLaunch = SelectionCapturePromptGate()
        XCTAssertTrue(nextLaunch.shouldPrompt(for: .accessibility))
        XCTAssertTrue(nextLaunch.shouldPrompt(for: .automation))
    }

    func testSettingsButtonsTargetTheCorrectPrivacyPanes() {
        XCTAssertEqual(SelectionCapturePermission.accessibility.settingsURL.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertEqual(SelectionCapturePermission.automation.settingsURL.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        XCTAssertNotEqual(SelectionCapturePermission.accessibility.message, SelectionCapturePermission.automation.message)
        XCTAssertFalse(SelectionCapturePermission.accessibility.settingsButtonTitle.isEmpty)
        XCTAssertFalse(SelectionCapturePermission.automation.settingsButtonTitle.isEmpty)
    }

    @MainActor
    func testBlockedCaptureEndsGeneratingRevealsDashboardAndClearsStaleAction() throws {
        // Constructor suppresses startup registrations, workers and permission APIs.
        // The runner must still isolate eager property defaults before constructing it.
        let env = ProcessInfo.processInfo.environment
        guard let isolated = env["VOICEHUB_APP_SUPPORT_DIR"], isolated != "",
              env["VOICEHUB_MODELS_ROOT"]?.hasPrefix(isolated + "/") == true else {
            throw XCTSkip("Needs isolated VOICEHUB_APP_SUPPORT_DIR and VOICEHUB_MODELS_ROOT")
        }
        VoiceAppState.navigationFixtureConstruction = true
        defer { VoiceAppState.navigationFixtureConstruction = false }
        let state = VoiceAppState()
        var revealed = 0
        state.revealDashboard = { revealed += 1 }
        for permission in [SelectionCapturePermission.accessibility, .automation] {
            state.playbackState = .generating
            state.dashboardShowsSettings = true
            state.completeSelectionCapture(.permissionBlocked(permission), context: "fake")
            XCTAssertEqual(state.playbackState, .idle)
            XCTAssertEqual(state.ttsNotice, permission.message)
            XCTAssertEqual(state.selectionCapturePermission, permission)
            XCTAssertFalse(state.dashboardShowsSettings, "permission notice belongs to the dashboard, not Settings")
        }
        XCTAssertEqual(revealed, 2)
        state.completeSelectionCapture(.text(" \n"), context: "fake")
        XCTAssertEqual(state.ttsNotice, L("No text selected. Highlight text in another app, then Speak Selection."))
        XCTAssertNil(state.selectionCapturePermission)
        XCTAssertEqual(revealed, 2, "no selection is not a permission prompt")
        state.completeSelectionCapture(.failed, context: "fake")
        XCTAssertNil(state.selectionCapturePermission)
        XCTAssertEqual(revealed, 3)
    }
}

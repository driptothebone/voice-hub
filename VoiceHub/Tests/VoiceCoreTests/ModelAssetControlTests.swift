import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// models.* control commands: argument checks that answer before the app
/// state is touched (no app state exists here, so nothing reaches it).
final class ModelAssetControlTests: XCTestCase {
    private func call(_ cmd: String, _ args: JSONValue) -> ControlResult? {
        let recorder = ControlReplyRecorder()
        let request = ControlRequest(cmd: cmd, args: args)
        let handler = try? XCTUnwrap(AppControlRouter.handlers[cmd])
        handler?(ControlCall(request: request, body: Data(), reply: recorder.replier(), appState: nil))
        XCTAssertTrue(recorder.closed, "\(cmd) must answer synchronously here")
        return recorder.result
    }

    func testTheRouterKnowsEveryModelsCommand() {
        for cmd in ["models.list", "models.install", "models.verify", "models.remove", "models.enable"] {
            XCTAssertNotNil(AppControlRouter.handlers[cmd], cmd)
        }
    }

    func testUnknownModelsAreNotFoundWithTheAvailableIds() {
        for cmd in ["models.install", "models.verify"] {
            for model in ["large-v4", "../ggml-large-v3", ""] {
                let result = call(cmd, ["model": .string(model)])
                XCTAssertEqual(result?.ok, false)
                if model.isEmpty {
                    XCTAssertEqual(result?.error?.code, .invalidArgument, "\(cmd) \(model)")
                } else {
                    XCTAssertEqual(result?.error?.code, .notFound, "\(cmd) \(model)")
                    XCTAssertEqual(result?.error?.details?["available"], ["large-v3", "large-v3-turbo", "base", "small", "medium", "kokoro", "piper"])
                    XCTAssertEqual(result?.error?.hint, "voice-hub models list")
                }
            }
        }
        XCTAssertEqual(call("models.install", [:])?.error?.code, .invalidArgument)
    }

    func testRemoveNeedsConfirmation() {
        let result = call("models.remove", ["model": "large-v3-turbo"])
        XCTAssertEqual(result?.error?.code, .confirmationRequired)
        XCTAssertEqual(call("models.remove", ["model": "large-v3-turbo", "confirm": false])?.error?.code,
                       .confirmationRequired)
        XCTAssertEqual(call("models.remove", ["model": "nope", "confirm": true])?.error?.code, .notFound)
    }

    func testInstallModeMustBeDownloadOrRepair() {
        for mode in ["verify", "fast", ""] {
            let result = call("models.install", ["model": "large-v3", "mode": .string(mode)])
            XCTAssertEqual(result?.error?.code, .invalidArgument, mode)
            XCTAssertEqual(result?.error?.details?["allowed"], ["download", "repair"])
        }
    }

    func testEnableNeedsAnEngineAndAState() {
        XCTAssertEqual(call("models.enable", ["enabled": true])?.error?.code, .invalidArgument)
        XCTAssertEqual(call("models.enable", ["engine": "whisper"])?.error?.code, .invalidArgument)
        XCTAssertEqual(call("models.enable", ["engine": "whisper", "enabled": "yes"])?.error?.code, .invalidArgument)
    }

    func testErrorCodesMapToTheDocumentedExitCodes() {
        XCTAssertEqual(ControlErrorCode.busy.exitCode.rawValue, 8)
        XCTAssertEqual(ControlErrorCode.unavailable.exitCode.rawValue, 9)
        XCTAssertEqual(ControlErrorCode.notFound.exitCode.rawValue, 5)
        XCTAssertEqual(VoiceAppState.unknownModel("x").code, .notFound)
    }
}

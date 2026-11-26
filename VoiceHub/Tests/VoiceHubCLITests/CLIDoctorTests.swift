import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `doctor`: the app's report, the keyless same-Mac HTTP check (the way a
/// Hermes voice script calls Voice Hub) and the exit codes 0 / 7 / 3.
final class CLIDoctorTests: XCTestCase {
    private func report(issues: [JSONValue] = [], apiEnabled: Bool = true, requireKeyLocal: Bool = false,
                        port: Int = 8788) -> JSONValue {
        var report = Fixtures.doctor.objectValue!
        var network = Fixtures.network.objectValue!
        network["api"] = ["enabled": .bool(apiEnabled), "state": apiEnabled ? "ready" : "stopped",
                          "address": apiEnabled ? .string("127.0.0.1:\(port)") : nil, "error": nil]
        network["require_key_local"] = .bool(requireKeyLocal)
        network["port"] = .int(port)
        report["network"] = .object(network)
        report["issues"] = .array(issues)
        return .object(report)
    }

    private func harness(_ report: JSONValue) -> CLIHarness {
        let cli = CLIHarness()
        cli.control.replies["doctor"] = report
        cli.http.routes["GET /health"] = jsonBody(["status": "ok"])
        cli.http.routes["GET /voices"] = jsonBody(["voices": []])
        return cli
    }

    /// The headless Linux server reports `permissions: {}` and a `dictation`
    /// object without `shortcut`: neither section is printed.
    func testServerWithoutPermissionsOrShortcutPrintsNeitherSection() {
        var linux = report().objectValue!
        linux["permissions"] = .object([:])
        linux["dictation"] = ["whisper_enabled": true, "whisper_ready": true]
        let run = harness(.object(linux)).run(["doctor"])
        XCTAssertEqual(run.code, 0, run.out)
        XCTAssertTrue(run.out.hasPrefix("Voice Hub 1.6.43 (build 1.6.43) is running.\n\nModels:\n"), run.out)
        XCTAssertFalse(run.out.contains("Permissions:"), run.out)
        XCTAssertFalse(run.out.contains("Dictation shortcut"), run.out)
    }

    func testHealthyMacExitsZeroAndProbesWithoutAKey() {
        let cli = harness(report(port: 18788))
        let run = cli.run(["--yes", "--api-key", "dummy-remote-key", "doctor"])
        XCTAssertEqual(run.code, 0, run.out)
        XCTAssertEqual(cli.http.paths, ["GET /health", "GET /voices"])
        for request in cli.http.requests {
            XCTAssertEqual(request.url?.host, "127.0.0.1")
            XCTAssertEqual(request.url?.port, 18788, "the probe uses the app's configured port")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "the probe is keyless, like Hermes")
        }
        XCTAssertTrue(run.out.hasPrefix("Voice Hub 1.6.43 (build 1.6.43) is running.\n\nPermissions:\n  Microphone: granted\n"))
        XCTAssertTrue(run.out.contains("  \(CLIPlatform.sameMachineTitle) HTTP check at 127.0.0.1:18788: /health 200, /voices 200\n"))
        XCTAssertTrue(run.out.hasSuffix("No problems found.\n"))
    }

    /// Only an "action" issue (a blocked microphone: a person must change
    /// System Settings) exits 7. The issues are the app's real ones.
    func testOnlyActionIssuesExitSeven() {
        let denied: JSONValue = ["id": "microphone", "severity": "action",
                                 "message": "Voice Hub isn't allowed to use the microphone, so dictation can't start.",
                                 "action": "System Settings → Privacy & Security → Microphone → turn on Voice Hub"]
        let cli = harness(report(issues: [denied]))
        let run = cli.run(["doctor"])
        XCTAssertEqual(run.code, 7)
        XCTAssertTrue(run.out.hasSuffix("Problems:\n  - [action] Voice Hub isn't allowed to use the microphone, so dictation can't start.\n    Step: System Settings → Privacy & Security → Microphone → turn on Voice Hub\n"))
        let json = cli.run(["--json", "doctor"])
        XCTAssertEqual(json.code, 7)
        XCTAssertEqual(try JSONValue.decode(Data(json.out.utf8))["issues"], [denied])

        // Microphone not asked yet, Accessibility and Automation: no person needed.
        let notYet: JSONValue = ["id": "microphone", "severity": "info",
                                 "message": "macOS hasn't asked about the microphone yet. It will ask the first time you dictate; approve it then.",
                                 "action": "Start a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks"]
        let accessibility: JSONValue = ["id": "accessibility", "severity": "info",
                                        "message": "Without Accessibility, Voice Hub can't type transcripts straight into apps or check it is still the right place; it pastes from the clipboard instead.",
                                        "action": "System Settings → Privacy & Security → Accessibility → turn on Voice Hub"]
        let automation: JSONValue = ["id": "automation", "severity": "warning",
                                     "message": "Voice Hub isn't allowed to control System Events, so it can't paste transcripts or copy a selection to read aloud.",
                                     "action": "System Settings → Privacy & Security → Automation → Voice Hub → turn on System Events"]
        XCTAssertEqual(harness(report(issues: [notYet, accessibility, automation])).run(["doctor"]).code, 0,
                       "warnings and notes alone do not need a person")

        // A failed HTTP check next to a real action still exits 7.
        let both = harness(report(issues: [denied]))
        both.http.reachable = false
        XCTAssertEqual(both.run(["doctor"]).code, 7)
    }

    func testNotRunningExitsThree() {
        let cli = CLIHarness()
        cli.control.running = false
        XCTAssertEqual(cli.run(["doctor"]).code, 3)
        XCTAssertTrue(cli.http.requests.isEmpty)
    }

    func testAPIOffSkipsTheProbe() {
        let cli = harness(report(apiEnabled: false))
        let run = cli.run(["--json", "doctor", "--deep"])
        XCTAssertEqual(run.code, 0)
        XCTAssertTrue(cli.http.requests.isEmpty)
        XCTAssertEqual(try JSONValue.decode(Data(run.out.utf8))["probe"], ["skipped": "api_off"])
        XCTAssertTrue(cli.run(["doctor"]).out.contains("\(CLIPlatform.sameMachineTitle) HTTP check: skipped (the local API is off)"))
    }

    /// Every failed same-Mac HTTP check is a warning (a command or a setting
    /// fixes it), so it is reported but never exits 7.
    func testKeylessRefusalIsAWarning() {
        let open = harness(report())
        open.http.routes["GET /voices"] = jsonBody(["error": "unauthorized", "reason": "missing_key"], status: 401)
        let refused = open.run(["--json", "doctor"])
        XCTAssertEqual(refused.code, 0)
        let issues = try? JSONValue.decode(Data(refused.out.utf8))["issues"]
        XCTAssertEqual(issues, [["id": "api_probe_voices", "severity": "warning",
                                 "message": .string("The local API refused /voices without a key, so \(CLIPlatform.sameMachine) clients such as Hermes voice scripts fail."),
                                 "action": .string("Turn off Require a key from \(CLIPlatform.thisMachine) too (voice-hub --yes network require-key off), or give those clients a key.")]])

        let chosen = harness(report(requireKeyLocal: true))
        chosen.http.routes["GET /voices"] = jsonBody(["error": "unauthorized", "reason": "missing_key"], status: 401)
        let warned = chosen.run(["--json", "doctor"])
        XCTAssertEqual(warned.code, 0)
        XCTAssertEqual((try? JSONValue.decode(Data(warned.out.utf8)))?["issues"]?.arrayValue?.first?["severity"], "warning")
    }

    func testUnreachableAPIIsAWarning() {
        let cli = harness(report())
        cli.http.reachable = false
        let run = cli.run(["--json", "doctor"])
        XCTAssertEqual(run.code, 0)
        let object = try? JSONValue.decode(Data(run.out.utf8))
        XCTAssertEqual(object?["probe"], ["address": "127.0.0.1:8788", "health": ["status": nil, "ok": false]])
        XCTAssertEqual(object?["issues"], [["id": "api_probe_health", "severity": "warning",
                                            "message": "The local API did not answer /health at 127.0.0.1:8788.",
                                            "action": "Check the listener with: voice-hub network status (Settings → Local API Server in Voice Hub)"]])
        XCTAssertEqual(cli.http.paths, ["GET /health"], "nothing more is tried once /health has no answer")
    }

    /// --deep on a Mac without the Whisper model: /stt answers 400 unknown
    /// model. That is a download away, not a macOS approval.
    func testMissingWhisperModelPointsToTheDownload() {
        let cli = harness(report())
        cli.http.routes["POST /tts"] = HTTPReply(status: 200, contentType: "audio/wav", body: Fixtures.wav)
        cli.http.routes["POST /stt"] = jsonBody(["error": "unknown model", "model": "large-v3", "available": []], status: 400)
        let run = cli.run(["--json", "doctor", "--deep"])
        XCTAssertEqual(run.code, 0)
        let issues = (try? JSONValue.decode(Data(run.out.utf8)))?["issues"]
        XCTAssertEqual(issues, [["id": "api_probe_stt", "severity": "warning",
                                 "message": "/stt could not use the selected Whisper model large-v3: it is not downloaded.",
                                 "action": "Download it with: voice-hub models download large-v3 (or choose an installed model: voice-hub models list)"]])

        let busy = harness(report())
        busy.http.routes["GET /voices"] = jsonBody(["error": "server busy"], status: 503)
        let text = busy.run(["doctor"])
        XCTAssertEqual(text.code, 0)
        XCTAssertTrue(text.out.hasSuffix("  - [warning] /voices answered 503: Voice Hub was busy with other requests.\n    Step: Run voice-hub doctor again in a moment.\n"), text.out)
    }

    func testDeepRoundTripsSpeechThroughTheAPI() {
        let cli = harness(report())
        cli.http.handler = { request in
            switch "\(request.httpMethod ?? "") \(request.url?.path ?? "")" {
            case "GET /health": return jsonBody(["status": "ok"])
            case "GET /voices": return jsonBody(["voices": []])
            case "POST /tts":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "audio/wav")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(request.httpBody, Data(#"{"text":"Voice Hub check"}"#.utf8))
                return HTTPReply(status: 200, contentType: "audio/wav", body: Fixtures.wav)
            case "POST /stt":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "audio/wav")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
                XCTAssertEqual(request.httpBody, Fixtures.wav)
                return jsonBody(["text": "Voice Hub check.", "id": "j"])
            default: return HTTPReply(status: 404)
            }
        }
        let run = cli.run(["--json", "doctor", "--deep"])
        XCTAssertEqual(run.code, 0, run.out)
        XCTAssertEqual(cli.http.paths, ["GET /health", "GET /voices", "POST /tts", "POST /stt"])
        XCTAssertEqual(try JSONValue.decode(Data(run.out.utf8))["probe"],
                       ["address": "127.0.0.1:8788", "health": ["status": 200, "ok": true], "voices": ["status": 200, "ok": true],
                        "tts": ["status": 200, "ok": true, "bytes": 40], "stt": ["status": 200, "ok": true, "text": "Voice Hub check."]])
        XCTAssertTrue(cli.run(["doctor", "--deep"]).out.contains(": /health 200, /voices 200, /tts 200, /stt 200\n"))
    }

    func testDeepStopsWhenSpeechFails() {
        let cli = harness(report())
        cli.http.routes["POST /tts"] = jsonBody(["error": "kokoro disabled"], status: 503)
        let run = cli.run(["--json", "doctor", "--deep"])
        XCTAssertEqual(run.code, 0, "an engine that is off is a command away: voice-hub models enable")
        let object = try? JSONValue.decode(Data(run.out.utf8))
        XCTAssertEqual(object?["probe"]?["stt"], ["skipped": "tts_failed"])
        XCTAssertEqual(object?["issues"], [["id": "api_probe_tts", "severity": "warning",
                                            "message": "/tts answered 503: the kokoro engine is turned off.",
                                            "action": "Turn it on with: voice-hub models enable kokoro"]])
        XCTAssertFalse(cli.http.paths.contains("POST /stt"))

        let other = harness(report())
        other.http.routes["POST /tts"] = jsonBody(["error": "no voices installed"], status: 503)
        let generic = try? JSONValue.decode(Data(other.run(["--json", "doctor", "--deep"]).out.utf8))
        XCTAssertEqual(generic?["issues"]?.arrayValue?.first?["message"], "/tts answered 503: the engine is off or its model is missing.")
    }
}

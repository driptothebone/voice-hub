import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// The HTTP side: requests to another device's API (and the local fallback),
/// and the mapping of HTTP failures to exit codes.
final class VoiceHubCLITests: XCTestCase {
    private let remote = ["--host", "100.101.102.103"]

    func testRequestBuildingSortsQueryAndSendsTheKeyOnlyAsBearer() throws {
        let base = try CLIRequest.baseURL(host: "100.101.102.103", port: 9000)
        let request = CLIRequest.make(baseURL: base, path: "/stt", query: ["model": "large-v3", "async": "1"],
                                      method: "POST", headers: ["Content-Type": "audio/wav"], body: Data([1]),
                                      apiKey: "dummy-key", timeout: 5)
        XCTAssertEqual(request.url?.absoluteString, "http://100.101.102.103:9000/stt?async=1&model=large-v3")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer dummy-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "audio/wav")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 5)
        XCTAssertNil(CLIRequest.make(baseURL: base, path: "health").value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(try CLIRequest.baseURL(host: "::1", port: 8788).absoluteString, "http://[::1]:8788")
        XCTAssertEqual(try CLIRequest.baseURL(host: "[::1]", port: 8788).absoluteString, "http://[::1]:8788")
        XCTAssertEqual(try CLIRequest.baseURL(host: "2001:db8::1", port: 8788).absoluteString, "http://[2001:db8::1]:8788")
        XCTAssertNoThrow(try CLIRequest.baseURL(host: "2001:db8::1%en0", port: 8788), "an IPv6 zone is allowed")
        XCTAssertEqual(try CLIRequest.baseURL(host: "studio.local", port: 8788).absoluteString, "http://studio.local:8788")
    }

    /// A host that cannot form a URL used to trap on a force unwrap (exit 133).
    func testUnusableHostIsAUsageErrorNotACrash() {
        for host in ["a|b", "a^b", "foo<bar", "x{y}", "a\"b", "[::1", "studio:8788", "100.101.102.103:8788", "a:b"] {
            XCTAssertThrowsError(try CLIRequest.baseURL(host: host, port: 8788), host) { error in
                XCTAssertEqual((error as? ControlError)?.code, .invalidArgument, host)
            }
            let cli = CLIHarness()
            let run = cli.run(["--host", host, "status"])
            XCTAssertEqual(run.code, 2, host)
            XCTAssertTrue(run.err.hasPrefix("voice-hub: --host must be a host name or an IP address.\n"), "\(host): \(run.err)")
            XCTAssertTrue(cli.http.requests.isEmpty, host)
            XCTAssertTrue(cli.control.sent.isEmpty, host)
        }
    }

    /// The CLI does not link VoiceCore, so it keeps its own list of the
    /// Whisper models Voice Hub can download (exit 9 "not downloaded" rather
    /// than exit 5 "unknown"). It must match the pinned model manifest the
    /// app's ModelAssets mirror.
    func testDownloadableWhisperModelsMatchTheManifest() throws {
        let root = URL(fileURLWithPath: #filePath)   // …/VoiceHub/Tests/VoiceHubCLITests/VoiceHubCLITests.swift
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("scripts/model-manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let installs = try XCTUnwrap(manifest["assets"] as? [[String: Any]]).compactMap { $0["install"] as? String }
        let whisper = Set(installs.compactMap { install -> String? in
            guard install.hasPrefix("whisper/ggml-"), install.hasSuffix(".bin") else { return nil }
            return String(install.dropFirst("whisper/ggml-".count).dropLast(".bin".count))
        })
        XCTAssertFalse(whisper.isEmpty)
        XCTAssertEqual(whisper, CLIHTTPErrors.downloadableWhisperModels)
    }

    func testHTTPErrorsMapToTheDocumentedExitCodes() {
        func code(_ status: Int, _ body: String = "") -> ControlErrorCode {
            CLIHTTPErrors.map(status: status, body: Data(body.utf8)).code
        }
        XCTAssertEqual(code(401, #"{"error":"unauthorized","reason":"missing_key"}"#), .unauthorized)
        XCTAssertEqual(code(403, #"{"error":"forbidden","reason":"missing_scope","required_scope":"stt"}"#), .forbidden)
        XCTAssertEqual(code(404, #"{"error":"unknown job","state":"unknown"}"#), .notFound)
        XCTAssertEqual(code(400, #"{"error":"unknown voice","voice":"Zed","available":["River"]}"#), .notFound)
        XCTAssertEqual(code(400, #"{"error":"unknown model","model":"tiny"}"#), .notFound)
        XCTAssertEqual(code(400, #"{"error":"unknown model","model":"large-v3-turbo"}"#), .unavailable, "downloadable: not downloaded")
        XCTAssertEqual(code(400, #"{"error":"unknown model","model":"Large-V3"}"#), .unavailable)
        XCTAssertEqual(code(400, #"{"error":"unknown model","model":"tiny","reason":"not_installed"}"#), .unavailable)
        XCTAssertEqual(CLIHTTPErrors.map(status: 400, body: Data(#"{"error":"unknown model","model":"tiny"}"#.utf8),
                                         modelRequested: false).code, .unavailable, "the app's own default is missing")
        XCTAssertEqual(code(400, #"{"error":"voice unavailable"}"#), .unavailable)
        XCTAssertEqual(code(400, #"{"error":"audio decode failed"}"#), .invalidArgument)
        XCTAssertEqual(code(400, #"{"error":"empty text"}"#), .invalidArgument)
        XCTAssertEqual(code(413), .invalidArgument)
        XCTAssertEqual(code(429), .busy)
        XCTAssertEqual(code(503, #"{"error":"job queue full"}"#), .busy)
        XCTAssertEqual(code(503, #"{"error":"server busy"}"#), .busy, "too many connections or uploads: try again")
        XCTAssertEqual(code(503, #"{"error":"server busy"}"#).exitCode.rawValue, 8)
        XCTAssertEqual(code(503, #"{"error":"whisper disabled"}"#), .unavailable)
        XCTAssertEqual(code(503, #"{"error":"whisper disabled"}"#).exitCode.rawValue, 9)
        XCTAssertEqual(code(500, #"{"error":"synthesis failed"}"#), .failed)
        XCTAssertEqual(CLIExitCode.unauthorized.rawValue, 4)
        XCTAssertEqual(code(401).exitCode, .unauthorized)
        XCTAssertEqual(code(403).exitCode, .unauthorized)

        let scope = CLIHTTPErrors.map(status: 403, body: Data(#"{"error":"forbidden","reason":"missing_scope","required_scope":"tts"}"#.utf8))
        XCTAssertEqual(scope.message, "This API key does not have the tts scope.")
        XCTAssertEqual(scope.details?["required_scope"], "tts")
        let expired = CLIHTTPErrors.map(status: 401, body: Data(#"{"error":"unauthorized","reason":"expired_key"}"#.utf8))
        XCTAssertEqual(expired.message, "This API key has expired.")
        let openAI = CLIHTTPErrors.map(status: 400, body: Data(#"{"error":{"message":"bad format","code":"x"}}"#.utf8))
        XCTAssertEqual(openAI.message, "Unsupported audio: bad format.")
        let voice = CLIHTTPErrors.map(status: 400, body: Data(#"{"error":"unknown voice","voice":"Zed","available":["River"]}"#.utf8))
        XCTAssertEqual(voice.details?["available"], ["River"])
        let busy = CLIHTTPErrors.map(status: 503, body: Data(#"{"error":"server busy"}"#.utf8))
        XCTAssertEqual(busy.message, "Voice Hub is busy: too many requests or uploads at once.")
        XCTAssertEqual(busy.hint, "Try again in a moment.")
        let off = CLIHTTPErrors.map(status: 503, body: Data(#"{"error":"kokoro disabled"}"#.utf8))
        XCTAssertEqual(off.hint, "Turn it on with: voice-hub models enable kokoro")
        let notDownloaded = CLIHTTPErrors.map(status: 503, body: Data(#"{"error":"kokoro not installed","reason":"not_installed"}"#.utf8))
        XCTAssertEqual(notDownloaded.message, "The Kokoro voice model is not downloaded.")
        XCTAssertEqual(notDownloaded.hint, "Download it with: voice-hub models download kokoro")
        XCTAssertEqual(notDownloaded.code, .unavailable, "exit 9: a step to take, not a retry")
        let missing = CLIHTTPErrors.map(status: 400, body: Data(#"{"error":"unknown model","model":"large-v3"}"#.utf8))
        XCTAssertEqual(missing.message, "The Whisper model large-v3 is not downloaded.")
        XCTAssertEqual(missing.hint, "Download it with: voice-hub models download large-v3")
    }

    func testRemoteStatusReadsHealthInTheStatusShape() {
        let cli = CLIHarness()
        cli.http.routes["GET /health"] = jsonBody(["status": "ok", "app": "Voice Hub", "version": "1.6.43", "build": "1.6.43",
                                                   "whisper": true, "piper": false,
                                                   "enabled": ["whisper": true, "kokoro": true, "piper": false]])
        let human = cli.run(remote + ["status"])
        XCTAssertEqual(human.code, 0)
        XCTAssertEqual(human.out, "Voice Hub 1.6.43 (build 1.6.43)\nWhisper: ready\nKokoro: unavailable (not reported)\nPiper: off\n")
        XCTAssertTrue(cli.control.sent.isEmpty, "another device is never asked over the local control channel")
        XCTAssertEqual(cli.http.requests.first?.url?.absoluteString, "http://100.101.102.103:8788/health")

        let json = cli.run(remote + ["--json", "status"])
        XCTAssertEqual(json.out, #"{"app":{"build":"1.6.43","version":"1.6.43"},"engines":{"kokoro":{"enabled":true,"ready":null},"piper":{"enabled":false,"ready":false},"whisper":{"enabled":true,"ready":true}},"ok":true,"via":"http"}"# + "\n")
    }

    func testRemoteTranscribeSendsRawAudioWithTheKeyAndNeverPrintsIt() {
        let cli = CLIHarness()
        cli.system.files["clip.ogg"] = Data([9, 9, 9])
        cli.http.routes["POST /stt"] = jsonBody(["id": "JOB-7", "state": "queued", "kind": "stt", "engine": "whisper"], status: 202)
        cli.http.routes["GET /jobs/JOB-7"] = jsonBody(["id": "JOB-7", "kind": "stt", "engine": "whisper", "state": "done", "text": "bonjour"])
        let run = cli.run(remote + ["--yes", "--api-key", "dummy-secret-value", "transcribe", "clip.ogg", "--model", "large-v3-turbo"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "bonjour\n")
        let request = cli.http.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "http://100.101.102.103:8788/stt?async=1&model=large-v3-turbo")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer dummy-secret-value")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.httpBody, Data([9, 9, 9]))
        XCTAssertEqual(cli.http.requests[1].url?.absoluteString, "http://100.101.102.103:8788/jobs/JOB-7")
        XCTAssertEqual(cli.http.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer dummy-secret-value",
                       "a key may poll only its own jobs, so the same key polls")

        cli.http.routes["POST /stt"] = jsonBody(["error": "unauthorized", "reason": "invalid_key"], status: 401)
        let refused = cli.run(remote + ["--yes", "--api-key", "dummy-secret-value", "transcribe", "clip.ogg"])
        XCTAssertEqual(refused.code, 4)
        XCTAssertEqual(refused.err, "Sending 3 bytes of audio…\nvoice-hub: Voice Hub did not accept this API key.\nHint: Pass --api-key or set VOICEHUB_API_KEY. Create a key on the Mac that runs Voice Hub with: voice-hub --yes keys create <name>\n")
        for output in [run.out, run.err, refused.out, refused.err] { XCTAssertFalse(output.contains("dummy-secret-value")) }
    }

    func testRemoteSpeakPlaysHereAndOutWritesTheFile() {
        let cli = CLIHarness()
        cli.http.routes["POST /tts"] = HTTPReply(status: 200, contentType: "audio/wav", body: Fixtures.wav)
        let played = cli.run(remote + ["speak", "Hello", "--voice", "piper:en_US-ljspeech-high"])
        XCTAssertEqual(played.code, 0, played.err)
        XCTAssertEqual(played.out, "")
        XCTAssertEqual(cli.system.runs.first?.0, "/usr/bin/afplay")
        XCTAssertEqual(cli.system.runs.first?.1, ["/tmp/vh-test/speech.wav"])
        XCTAssertEqual(cli.system.removed, ["/tmp/vh-test/speech.wav"])
        let body = try? JSONValue.decode(cli.http.requests[0].httpBody ?? Data())
        XCTAssertEqual(body, ["text": "Hello", "engine": "piper", "voice": "en_US-ljspeech-high"])
        XCTAssertEqual(cli.http.requests[0].value(forHTTPHeaderField: "Accept"), "audio/wav")

        let saved = cli.run(remote + ["speak", "Hello", "--out", "out.wav"])
        XCTAssertEqual(saved.out, "Saved 40 bytes of WAV audio to out.wav.\n")
        XCTAssertEqual(cli.system.files["out.wav"], Fixtures.wav)

        cli.http.routes["POST /tts"] = HTTPReply(status: 200, contentType: "text/plain", body: Data("nope".utf8))
        XCTAssertEqual(cli.run(remote + ["speak", "Hello", "--out", "bad.wav"]).code, 1)
        XCTAssertNil(cli.system.files["bad.wav"])
    }

    func testAudioFileChecks() {
        let cli = CLIHarness()
        XCTAssertEqual(cli.run(["transcribe", "missing.wav"]).code, 2)
        cli.system.files["empty.wav"] = Data()
        let empty = cli.run(["transcribe", "empty.wav"])
        XCTAssertEqual(empty.code, 2)
        XCTAssertEqual(empty.err, "voice-hub: The audio file is empty.\n")
        XCTAssertTrue(cli.control.sent.isEmpty)
    }
}

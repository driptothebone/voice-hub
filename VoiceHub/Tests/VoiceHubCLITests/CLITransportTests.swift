import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// Which door each command uses: the control channel, the 127.0.0.1 HTTP
/// fallback, or another device's API; plus --yes and exit codes.
final class CLITransportTests: XCTestCase {
    private func health() -> HTTPReply {
        jsonBody(["status": "ok", "version": "1.6.43", "build": "1.6.43", "whisper": true, "kokoro": true, "piper": false,
                  "enabled": ["whisper": true, "kokoro": true, "piper": true]])
    }

    func testLocalCommandsUseTheControlChannelOnly() {
        let cli = CLIHarness()
        cli.control.replies["status"] = Fixtures.status
        XCTAssertEqual(cli.run(["status"]).code, 0)
        XCTAssertEqual(cli.control.commands, ["status"])
        XCTAssertTrue(cli.http.requests.isEmpty)
        XCTAssertEqual(cli.socketPaths, ["/tmp/vh-test/control.sock"])

        // An explicit loopback --host is still this Mac.
        let loopback = CLIHarness()
        loopback.control.replies["settings.list"] = ["settings": []]
        XCTAssertEqual(loopback.run(["--host", "localhost", "settings", "list"]).code, 0)
        XCTAssertEqual(loopback.control.commands, ["settings.list"])
    }

    func testUseCommandsFallBackToLocalHTTPWhenTheControlChannelIsDown() {
        let cli = CLIHarness()
        cli.environment["VOICEHUB_SERVER_PORT"] = "8790"
        cli.environment["VOICEHUB_API_KEY"] = "dummy-local-key"
        cli.control.running = false
        cli.http.routes["GET /health"] = health()
        let run = cli.run(["--yes", "status"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(cli.control.commands, ["status"])
        XCTAssertEqual(cli.http.requests.first?.url?.absoluteString, "http://127.0.0.1:8790/health")
        XCTAssertEqual(cli.http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer dummy-local-key")
        XCTAssertTrue(run.out.hasPrefix("Voice Hub 1.6.43 (build 1.6.43)\nWhisper: ready\nKokoro: ready\nPiper: unavailable\n"))

        cli.http.routes["GET /voices"] = jsonBody(["default": "River", "voices": [["name": "River", "id": "af_river"]]])
        XCTAssertEqual(cli.run(["--yes", "voices"]).out, "River (af_river) [default]\n")

        cli.system.files["a.wav"] = Data([1])
        cli.http.routes["POST /stt"] = jsonBody(["id": "J1", "state": "queued", "kind": "stt", "engine": "whisper"], status: 202)
        cli.http.routes["GET /jobs/J1"] = jsonBody(["id": "J1", "kind": "stt", "engine": "whisper", "state": "done", "text": "fallback text"])
        XCTAssertEqual(cli.run(["--yes", "transcribe", "a.wav"]).out, "fallback text\n")
        XCTAssertEqual(cli.http.requests.suffix(2).map { $0.url?.absoluteString ?? "" },
                       ["http://127.0.0.1:8790/stt?async=1", "http://127.0.0.1:8790/jobs/J1"])
        XCTAssertEqual(cli.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer dummy-local-key",
                       "the job is polled with the key that created it")

        // speak: the app cannot read aloud, so the command synthesizes and plays here.
        cli.http.routes["POST /tts"] = HTTPReply(status: 200, contentType: "audio/wav", body: Fixtures.wav)
        let spoken = cli.run(["--yes", "--json", "speak", "Hello"])
        XCTAssertEqual(spoken.out, #"{"bytes":40,"ok":true,"played":true}"# + "\n")
        XCTAssertEqual(cli.system.runs.last?.0, "/usr/bin/afplay")
    }

    func testNothingRunningExitsThreeWithTheLaunchHint() {
        let cli = CLIHarness()
        cli.control.running = false
        cli.http.reachable = false
        let use = cli.run(["status"])
        XCTAssertEqual(use.code, 3)
        XCTAssertEqual(use.err, "voice-hub: Voice Hub is not running: its control channel is not reachable and nothing answered at 127.0.0.1:8788.\nHint: Start it with: voice-hub app launch\n")

        let admin = CLIHarness()
        admin.control.running = false
        for arguments in [["settings", "list"], ["languages"], ["models", "list"], ["keys", "list"], ["doctor"], ["app", "info"],
                          ["storage"], ["update", "check"]] {
            let run = admin.run(arguments)
            XCTAssertEqual(run.code, 3, "\(arguments)")
            XCTAssertTrue(run.err.contains("voice-hub app launch"), "\(arguments)")
        }
        XCTAssertTrue(admin.http.requests.isEmpty, "admin commands never fall back to HTTP")
    }

    func testLaunchFlagStartsTheAppAndRetries() {
        let cli = CLIHarness()
        cli.environment["VOICEHUB_APP_PATH"] = "/tmp/vh-test/Voice Hub.app"
        cli.system.directories.insert("/tmp/vh-test/Voice Hub.app")
        cli.control.running = false
        cli.control.replies = ["app.info": Fixtures.appInfo, "settings.list": ["settings": []]]
        cli.system.onRun = { _, _ in cli.control.running = true }
        let run = cli.run(["--launch", "settings", "list"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(cli.control.commands, ["settings.list", "app.info", "app.info", "settings.list"])
        XCTAssertEqual(cli.system.runs.count, 1)
        XCTAssertEqual(cli.system.runs[0].0, "/usr/bin/open")

        // A use command with --launch launches instead of falling back to HTTP.
        let use = CLIHarness()
        use.environment["VOICEHUB_APP_PATH"] = "/tmp/vh-test/Voice Hub.app"
        use.system.directories.insert("/tmp/vh-test/Voice Hub.app")
        use.control.running = false
        use.control.replies = ["app.info": Fixtures.appInfo, "status": Fixtures.status]
        use.system.onRun = { _, _ in use.control.running = true }
        XCTAssertEqual(use.run(["--launch", "status"]).code, 0)
        XCTAssertTrue(use.http.requests.isEmpty)
        XCTAssertEqual(use.control.commands.last, "status")
    }

    func testRemoteHostAllowsOnlyUseCommands() {
        let localOnly: [[String]] = [
            ["languages"], ["playback", "pause"], ["playback", "stop"], ["dictation", "start"], ["dictation", "stop"],
            ["dictation", "toggle"], ["--yes", "dictation", "cancel"], ["dictation", "insert-last"], ["history", "list"],
            ["history", "show", "1"], ["history", "copy"], ["history", "copy-last"], ["--yes", "history", "clear"],
            ["jobs", "list"], ["jobs", "retry", "j"], ["--yes", "jobs", "discard", "j"], ["jobs", "insert", "j"],
            ["models", "list"], ["models", "download", "large-v3"], ["models", "verify", "large-v3"],
            ["models", "repair", "large-v3"], ["--yes", "models", "remove", "large-v3"], ["models", "enable", "piper"],
            ["models", "disable", "piper"], ["settings", "list"], ["settings", "get", "a"], ["settings", "set", "a", "b"],
            ["audio", "devices"], ["network", "status"], ["network", "api", "on"], ["network", "access-log"],
            ["keys", "list"], ["keys", "create", "x"], ["--yes", "keys", "revoke", "x"], ["keys", "rename", "x", "y"],
            ["app", "launch"], ["app", "quit"], ["app", "info"], ["doctor"], ["storage"], ["update", "check"],
        ]
        let cli = CLIHarness()
        for arguments in localOnly {
            let run = cli.run(["--host", "100.101.102.103", "--json"] + arguments)
            XCTAssertEqual(run.code, 2, "\(arguments)")
            XCTAssertTrue(run.out.contains("works only on \(CLIPlatform.thisMachine)"), "\(arguments): \(run.out)")
        }
        XCTAssertTrue(cli.control.sent.isEmpty)
        XCTAssertTrue(cli.http.requests.isEmpty)

        let launch = cli.run(["--host", "100.101.102.103", "--launch", "status"])
        XCTAssertEqual(launch.code, 2)
        XCTAssertEqual(launch.err, "voice-hub: --launch works only on \(CLIPlatform.thisMachine).\nHint: Remove --launch or --host.\n")
        XCTAssertTrue(cli.http.requests.isEmpty)
    }

    /// A control-channel handler for an STT job that is queued, then running,
    /// then done (one state per poll).
    private func jobHandler(id: String = "JOB-9", states: [String]) -> (ControlRequest, Data?) throws -> ControlReply {
        var polls = 0
        return { request, _ in
            XCTAssertEqual(request.cmd, "api")
            switch request.args["path"]?.stringValue {
            case "/stt":
                XCTAssertEqual(request.args["query"]?["async"], "1")
                return ControlReply(result: ["status": 202, "content_type": "application/json"],
                                    body: Data(#"{"engine":"whisper","id":"\#(id)","kind":"stt","state":"queued"}"#.utf8))
            case "/jobs/\(id)":
                let state = states[min(polls, states.count - 1)]
                polls += 1
                return ControlReply(result: ["status": 200, "content_type": "application/json"], body: Data(state.utf8))
            default:
                throw ControlError(.notFound, "unexpected")
            }
        }
    }

    /// Small and large files alike: submit, then poll with progress.
    func testTranscribeAlwaysRunsAsAPolledJob() {
        let states = [#"{"id":"JOB-9","kind":"stt","queue_position":2,"state":"queued"}"#,
                      #"{"id":"JOB-9","kind":"stt","state":"running"}"#,
                      #"{"elapsed_ms":99129,"id":"JOB-9","kind":"stt","state":"done","text":"long text"}"#]
        for size in [3, 12 * 1024 * 1024] {
            let cli = CLIHarness()
            cli.system.files["long.wav"] = Data(count: size)
            cli.control.handler = jobHandler(states: states)
            let run = cli.run(["--json", "transcribe", "long.wav"])
            XCTAssertEqual(run.code, 0, run.out)
            XCTAssertEqual(run.out, [
                #"{"bytes":\#(size),"event":"progress","state":"uploading"}"#,
                #"{"event":"progress","job_id":"JOB-9","state":"queued"}"#,
                #"{"event":"progress","job_id":"JOB-9","queue_position":2,"state":"queued"}"#,
                #"{"event":"progress","job_id":"JOB-9","state":"running"}"#,
                #"{"job_id":"JOB-9","ok":true,"text":"long text"}"#,
            ].joined(separator: "\n") + "\n")
            XCTAssertEqual(cli.system.sleeps, [2, 2])
            XCTAssertEqual(cli.control.sent.first?.timeout, 600, "the upload is answered at once with a job id")
            XCTAssertEqual(cli.control.sent.last?.timeout, 30)
        }

        let human = CLIHarness()
        human.system.files["note.wav"] = Data(count: 3)
        human.control.handler = jobHandler(states: states)
        let text = human.run(["transcribe", "note.wav"])
        XCTAssertEqual(text.out, "long text\n")
        XCTAssertEqual(text.err, "Sending 3 bytes of audio…\nTranscription job JOB-9 accepted.\nTranscription queued (number 2 in the queue)…\nTranscription running…\n")
    }

    /// No time limit on the command's side: it keeps polling while the job is
    /// queued or running, and a few slow polls in a row are tolerated.
    func testTranscribeWaitsAsLongAsTheJobRuns() {
        let cli = CLIHarness()
        cli.system.files["long.wav"] = Data(count: 3)
        var polls = 0
        let submit = jobHandler(states: [])
        cli.control.handler = { request, body in
            guard request.args["path"]?.stringValue == "/jobs/JOB-9" else { return try submit(request, body) }
            polls += 1
            if polls == 5 || polls == 6 { throw ControlError(.timeout, "Voice Hub did not answer within 30 seconds.") }
            let state = polls < 2_000 ? #"{"id":"JOB-9","kind":"stt","state":"running"}"#
                : #"{"id":"JOB-9","kind":"stt","state":"done","text":"finally"}"#
            return ControlReply(result: ["status": 200, "content_type": "application/json"], body: Data(state.utf8))
        }
        let run = cli.run(["transcribe", "long.wav"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "finally\n")
        XCTAssertEqual(polls, 2_000)
        XCTAssertGreaterThan(cli.system.sleeps.reduce(0, +), 3_600, "well past the old 30-minute cap")
    }

    /// Failures name the job; a run that loses contact says how to pick the
    /// job up again with --job.
    func testTranscribeFailuresNameTheJob() {
        let cli = CLIHarness()
        cli.environment["VOICEHUB_SERVER_PORT"] = "8790"
        cli.control.running = false
        cli.system.files["long.wav"] = Data(count: 3)
        cli.http.routes["POST /stt"] = jsonBody(["id": "JOB-1", "state": "queued", "kind": "stt", "engine": "whisper"], status: 202)
        cli.http.routes["GET /jobs/JOB-1"] = jsonBody(["id": "JOB-1", "kind": "stt", "state": "failed", "error": "audio decode failed"])
        let failed = cli.run(["transcribe", "long.wav"])
        XCTAssertEqual(failed.code, 1)
        XCTAssertTrue(failed.err.hasSuffix("voice-hub: Transcription job JOB-1 failed: audio decode failed.\n"), failed.err)
        XCTAssertEqual(cli.http.requests.first?.url?.query, "async=1")
        let failedJSON = cli.run(["--json", "transcribe", "long.wav"])
        XCTAssertTrue(failedJSON.out.hasSuffix(#"{"error":{"code":"failed","details":{"job_id":"JOB-1"},"hint":null,"message":"Transcription job JOB-1 failed: audio decode failed."},"ok":false}"# + "\n"), failedJSON.out)

        // Polls that keep timing out: the job keeps running in the app.
        cli.http.handler = { request in
            if request.url?.path == "/stt" { return jsonBody(["id": "JOB-1", "state": "queued"], status: 202) }
            throw ControlError(.timeout, "Timed out waiting for Voice Hub.")
        }
        let lost = cli.run(["transcribe", "long.wav"])
        XCTAssertEqual(lost.code, 1)
        XCTAssertTrue(lost.err.contains("Transcription job JOB-1 accepted.\n"), "the id is on screen before any wait")
        XCTAssertTrue(lost.err.hasSuffix("voice-hub: Timed out waiting for Voice Hub. Transcription job JOB-1 may still finish in Voice Hub.\nHint: Get the text later with: voice-hub transcribe --job JOB-1 (Voice Hub keeps a finished result for 5 minutes).\n"), lost.err)
        XCTAssertEqual(cli.http.requests.suffix(4).map { $0.url?.path ?? "" }, Array(repeating: "/jobs/JOB-1", count: 4),
                       "three timeouts in a row are retried, the fourth gives up")
    }

    /// The app goes away while the job runs: the command reports the job and
    /// never starts over against the HTTP API (where another app may answer).
    func testTranscribeNeverFallsBackToHTTPOnceTheAppAnswered() {
        let cli = CLIHarness()
        cli.system.files["a.wav"] = Data(count: 3)
        let submit = jobHandler(states: [])
        cli.control.handler = { request, body in
            if request.args["path"]?.stringValue == "/stt" { return try submit(request, body) }
            throw ControlError.notRunning()
        }
        cli.http.routes["POST /stt"] = jsonBody(["id": "OTHER", "state": "queued"], status: 202)
        let run = cli.run(["transcribe", "a.wav"])
        XCTAssertEqual(run.code, 3)
        XCTAssertTrue(cli.http.requests.isEmpty, "the audio is not sent a second time")
        XCTAssertTrue(run.err.hasSuffix("voice-hub: Voice Hub is not answering, so transcription job JOB-9 could not be checked.\nHint: If Voice Hub is still running, try again: voice-hub transcribe --job JOB-9. A job does not survive Voice Hub quitting.\n"), run.err)
    }

    func testTranscribeJobWaitsForAnExistingJob() {
        let cli = CLIHarness()
        cli.control.handler = jobHandler(states: [#"{"id":"JOB-9","kind":"stt","state":"running"}"#,
                                                  #"{"id":"JOB-9","kind":"stt","state":"done","text":"picked up"}"#])
        let run = cli.run(["transcribe", "--job", "JOB-9"])
        XCTAssertEqual(run.code, 0, run.err)
        XCTAssertEqual(run.out, "picked up\n")
        XCTAssertEqual(run.err, "Waiting for transcription job JOB-9…\nTranscription running…\n")
        XCTAssertEqual(cli.control.args(0), #"{"headers":{},"method":"GET","path":"/jobs/JOB-9","query":{}}"#)
        XCTAssertTrue(cli.control.sent.allSatisfy { $0.body == nil }, "nothing is uploaded")
        let json = cli.run(["--json", "transcribe", "--job", "JOB-9"])
        XCTAssertEqual(json.out, #"{"job_id":"JOB-9","ok":true,"text":"picked up"}"# + "\n")

        let gone = CLIHarness()
        gone.control.replies["api"] = ["status": 404, "content_type": "application/json"]
        gone.control.bodies["api"] = Data(#"{"error":"unknown job","state":"unknown"}"#.utf8)
        let missing = gone.run(["transcribe", "--job", "JOB-0"])
        XCTAssertEqual(missing.code, 5)
        XCTAssertTrue(missing.err.contains("Voice Hub has no transcription job JOB-0."), missing.err)

        let speech = CLIHarness()
        speech.control.replies["api"] = ["status": 200, "content_type": "application/json"]
        speech.control.bodies["api"] = Data(#"{"engine":"kokoro","id":"T1","kind":"tts","state":"done"}"#.utf8)
        XCTAssertEqual(speech.run(["transcribe", "--job", "T1"]).code, 2)

        let remote = CLIHarness()
        remote.http.routes["GET /jobs/JOB-9"] = jsonBody(["id": "JOB-9", "kind": "stt", "state": "done", "text": "remote"])
        XCTAssertEqual(remote.run(["--yes", "--host", "100.101.102.103", "--api-key", "dummy-key", "transcribe", "--job", "JOB-9"]).out, "remote\n")
        XCTAssertEqual(remote.http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer dummy-key")

        // Nothing answers at all: the message does not claim the job was
        // running here, and the JSON error still names the job.
        let down = CLIHarness()
        down.control.running = false
        down.http.reachable = false
        let none = down.run(["--json", "transcribe", "--job", "JOB-9"])
        XCTAssertEqual(none.code, 3)
        let error = (try? JSONValue.decode(Data(none.out.utf8)))?["error"]
        XCTAssertEqual(error?["message"], "Voice Hub is not answering, so transcription job JOB-9 could not be checked.")
        XCTAssertEqual(error?["details"], ["job_id": "JOB-9"])
        XCTAssertEqual(down.http.requests.map { $0.url?.path ?? "" }, ["/jobs/JOB-9"], "nothing is uploaded")
    }

    /// D5: a model that is not downloaded is exit 9 (with the download step),
    /// a model Voice Hub does not know is exit 5.
    func testTranscribeModelErrors() {
        func run(_ arguments: [String], body: String) -> CLIRun {
            let cli = CLIHarness()
            cli.system.files["a.wav"] = Data(count: 3)
            cli.control.replies["api"] = ["status": 400, "content_type": "application/json"]
            cli.control.bodies["api"] = Data(body.utf8)
            return cli.run(["transcribe", "a.wav"] + arguments)
        }
        let defaultMissing = run([], body: #"{"available":[],"error":"unknown model","model":"large-v3"}"#)
        XCTAssertEqual(defaultMissing.code, 9)
        XCTAssertTrue(defaultMissing.err.hasSuffix("voice-hub: The selected Whisper model, large-v3, is not downloaded.\nHint: Download it with: voice-hub models download large-v3\n"), defaultMissing.err)
        let handAdded = run([], body: #"{"available":["large-v3"],"error":"unknown model","model":"medium"}"#)
        XCTAssertEqual(handAdded.code, 9, "the app's own selected model is missing: not the caller's typo")
        let turbo = run(["--model", "large-v3-turbo"], body: #"{"available":["large-v3"],"error":"unknown model","model":"large-v3-turbo"}"#)
        XCTAssertEqual(turbo.code, 9)
        XCTAssertTrue(turbo.err.contains("Hint: Download it with: voice-hub models download large-v3-turbo\n"), turbo.err)
        let medium = run(["--model", "medium"], body: #"{"available":["large-v3"],"error":"unknown model","model":"medium"}"#)
        XCTAssertEqual(medium.code, 9, "medium is a pinned download now")
        XCTAssertTrue(medium.err.contains("Hint: Download it with: voice-hub models download medium\n"), medium.err)
        let unknown = run(["--model", "tiny"], body: #"{"available":["large-v3"],"error":"unknown model","model":"tiny"}"#)
        XCTAssertEqual(unknown.code, 5)
        XCTAssertTrue(unknown.err.hasSuffix("voice-hub: Unknown model tiny.\nHint: List models with: voice-hub models list\n"), unknown.err)
        let flagged = run(["--model", "tiny"], body: #"{"error":"unknown model","model":"tiny","reason":"not_installed"}"#)
        XCTAssertEqual(flagged.code, 9, "the app may say outright that the model is not installed")
    }

    func testDestructiveCommandsNeedYes() {
        let destructive: [([String], String)] = [
            (["history", "clear"], "history.clear"), (["jobs", "discard", "j1"], "jobs.discard"),
            (["models", "remove", "large-v3-turbo"], "models.remove"), (["keys", "revoke", "phone"], "keys.revoke"),
            (["dictation", "cancel"], "dictation.cancel"),
        ]
        for (arguments, cmd) in destructive {
            let cli = CLIHarness()
            let refused = cli.run(arguments)
            XCTAssertEqual(refused.code, 6, "\(arguments)")
            XCTAssertTrue(refused.err.contains("Add --yes to confirm."), "\(arguments)")
            XCTAssertTrue(cli.control.sent.isEmpty, "\(arguments) must not reach the app")

            cli.console.stdinIsTerminal = true
            XCTAssertEqual(cli.run(["--json"] + arguments).code, 6, "--json never prompts")
            XCTAssertTrue(cli.control.sent.isEmpty)

            cli.console.input = ["no"]
            let declined = cli.run(arguments)
            XCTAssertEqual(declined.code, 6)
            XCTAssertTrue(declined.err.contains("Type yes to continue: "))
            XCTAssertTrue(cli.control.sent.isEmpty)

            cli.console.input = ["YES"]
            cli.control.replies[cmd] = ["done": true]
            XCTAssertEqual(cli.run(arguments).code, 0, "\(arguments)")
            XCTAssertEqual(cli.control.sent.last?.request.cmd, cmd)
            XCTAssertEqual(cli.control.sent.last?.request.args["confirm"], true)

            cli.console.stdinIsTerminal = false
            XCTAssertEqual(cli.run(["--yes"] + arguments).code, 0)
            XCTAssertEqual(cli.control.sent.last?.request.args["confirm"], true)
        }
    }

    func testEveryAppErrorCodeBecomesItsExitCode() {
        for code in ControlErrorCode.allCases where code != .notRunning {
            let cli = CLIHarness()
            cli.control.errors["models.list"] = ControlError(code, "Something about \(code.rawValue).", hint: "Do the thing.")
            let run = cli.run(["models", "list"])
            XCTAssertEqual(run.code, code.exitCode.rawValue, code.rawValue)
            XCTAssertEqual(run.err, "voice-hub: Something about \(code.rawValue).\nHint: Do the thing.\n")
        }
        let human = CLIHarness()
        human.control.errors["dictation.start"] = ControlError(.needsHuman, "Approve the Microphone prompt, then run again.",
                                                               hint: "System Settings → Privacy & Security → Microphone")
        XCTAssertEqual(human.run(["dictation", "start"]).code, 7)
        human.control.errors["models.install"] = ControlError(.busy, "A download is already running.")
        XCTAssertEqual(human.run(["models", "download", "large-v3"]).code, 8)
        human.control.errors["models.enable"] = ControlError(.unavailable, "The Whisper model is not installed.")
        XCTAssertEqual(human.run(["models", "enable", "whisper"]).code, 9)
    }

    func testSocketPathResolution() {
        let override = CLIHarness()
        override.control.replies["app.info"] = Fixtures.appInfo
        override.run(["app", "info"])
        XCTAssertEqual(override.socketPaths, ["/tmp/vh-test/control.sock"])

        let support = CLIHarness()
        support.environment = ["VOICEHUB_APP_SUPPORT_DIR": "/tmp/vh-test/support"]
        support.control.replies["app.info"] = Fixtures.appInfo
        support.run(["app", "info"])
        XCTAssertEqual(support.socketPaths, ["/tmp/vh-test/support/control/voicehub.sock"])

        let plain = CLIHarness()
        plain.environment = [:]
        plain.control.replies["app.info"] = Fixtures.appInfo
        plain.run(["app", "info"])
        XCTAssertEqual(plain.socketPaths, [defaultSocket(candidate: false)])

        let candidate = CLIHarness()
        candidate.environment = [:]
        candidate.system.executablePath = "/tmp/vh-test/Voice Hub Candidate.app/Contents/MacOS/voice-hub"
        candidate.system.files["/tmp/vh-test/Voice Hub Candidate.app/Contents/Info.plist"] = plist([
            "CFBundleIdentifier": "com.driptothebone.voicehub.candidate", "CFBundleShortVersionString": "1.6.43"])
        candidate.control.replies["app.info"] = Fixtures.appInfo
        candidate.run(["app", "info"])
        XCTAssertEqual(candidate.socketPaths, [defaultSocket(candidate: true)])
    }

    private let candidateApp = "/tmp/vh-test/Voice Hub Candidate.app"

    private func candidateHarness(insideTheApp: Bool) -> CLIHarness {
        let cli = CLIHarness()
        cli.environment = [:]
        if insideTheApp { cli.system.executablePath = candidateApp + "/Contents/MacOS/voice-hub" }
        cli.system.files[candidateApp + "/Contents/Info.plist"] = plist([
            "CFBundleIdentifier": "com.driptothebone.voicehub.candidate", "CFBundleShortVersionString": "1.6.43"])
        return cli
    }

    /// A test copy's command falls back to the test copy's port (18788),
    /// never to the installed app's 8788, unless a port is given.
    func testCandidateFallsBackToItsOwnPort() {
        let candidate = candidateHarness(insideTheApp: true)
        candidate.control.running = false
        candidate.http.routes["GET /health"] = health()
        XCTAssertEqual(candidate.run(["status"]).code, 0)
        XCTAssertEqual(candidate.http.requests.map { $0.url?.absoluteString ?? "" }, ["http://127.0.0.1:18788/health"])

        let down = candidateHarness(insideTheApp: true)
        down.control.running = false
        down.http.reachable = false
        let run = down.run(["status"])
        XCTAssertEqual(run.code, 3)
        XCTAssertTrue(run.err.contains("nothing answered at 127.0.0.1:18788"), run.err)

        let chosen = candidateHarness(insideTheApp: true)
        chosen.environment["VOICEHUB_SERVER_PORT"] = "9999"
        chosen.control.running = false
        chosen.http.routes["GET /health"] = health()
        chosen.run(["status"])
        XCTAssertEqual(chosen.http.requests.first?.url?.port, 9999)

        let flag = candidateHarness(insideTheApp: true)
        flag.control.running = false
        flag.http.routes["GET /health"] = health()
        flag.run(["--port", "8790", "status"])
        XCTAssertEqual(flag.http.requests.first?.url?.port, 8790)

        // An ordinary build, and another device, keep 8788.
        let plain = CLIHarness()
        plain.system.executablePath = "/tmp/vh-test/Voice Hub.app/Contents/MacOS/voice-hub"
        plain.system.files["/tmp/vh-test/Voice Hub.app/Contents/Info.plist"] = plist(["CFBundleIdentifier": "com.driptothebone.voicehub"])
        plain.control.running = false
        plain.http.routes["GET /health"] = health()
        plain.run(["status"])
        XCTAssertEqual(plain.http.requests.first?.url?.port, 8788)
        let remote = candidateHarness(insideTheApp: true)
        remote.http.routes["GET /health"] = health()
        remote.run(["--host", "100.101.102.103", "status"])
        XCTAssertEqual(remote.http.requests.first?.url?.absoluteString, "http://100.101.102.103:8788/health")
    }

    /// VOICEHUB_APP_PATH names the app the command works with: its bundle id
    /// picks the control socket's folder (and the fallback port) too.
    func testAppPathPicksThatAppsSocket() {
        let cli = candidateHarness(insideTheApp: false)
        cli.environment["VOICEHUB_APP_PATH"] = candidateApp
        cli.control.replies["app.info"] = Fixtures.appInfo
        cli.run(["app", "info"])
        XCTAssertEqual(cli.socketPaths, [defaultSocket(candidate: true)])

        cli.control.running = false
        cli.http.routes["GET /health"] = health()
        cli.run(["status"])
        XCTAssertEqual(cli.http.requests.first?.url?.port, 18788)

        // The explicit overrides still win.
        let support = candidateHarness(insideTheApp: false)
        support.environment = ["VOICEHUB_APP_PATH": candidateApp, "VOICEHUB_APP_SUPPORT_DIR": "/tmp/vh-test/support"]
        support.control.replies["app.info"] = Fixtures.appInfo
        support.run(["app", "info"])
        XCTAssertEqual(support.socketPaths, ["/tmp/vh-test/support/control/voicehub.sock"])

        // An app path without a readable Info.plist keeps the enclosing app's folder.
        let unknown = CLIHarness()
        unknown.environment = ["VOICEHUB_APP_PATH": "/tmp/vh-test/Elsewhere.app"]
        unknown.control.replies["app.info"] = Fixtures.appInfo
        unknown.run(["app", "info"])
        XCTAssertEqual(unknown.socketPaths, [defaultSocket(candidate: false)])
    }

    /// `app launch` with VOICEHUB_APP_PATH never takes another copy that
    /// answers on the same control channel for the app it was asked to open.
    func testLaunchRefusesAnotherAppOnTheSameChannel() {
        let cli = candidateHarness(insideTheApp: false)
        cli.environment["VOICEHUB_APP_PATH"] = candidateApp
        cli.control.replies["app.info"] = Fixtures.appInfo   // bundle com.driptothebone.voicehub
        let run = cli.run(["app", "launch"])
        XCTAssertEqual(run.code, 1)
        XCTAssertEqual(run.err, "voice-hub: Another Voice Hub (com.driptothebone.voicehub) answers on this control channel, not the app at \(candidateApp) (com.driptothebone.voicehub.candidate).\nHint: Give this copy its own folder with VOICEHUB_APP_SUPPORT_DIR, or quit the other copy if nothing uses it.\n")
        XCTAssertTrue(cli.system.runs.isEmpty)

        var info = Fixtures.appInfo.objectValue!
        info["bundle_id"] = "com.driptothebone.voicehub.candidate"
        cli.control.replies["app.info"] = .object(info)
        XCTAssertEqual(cli.run(["app", "launch"]).out, "Voice Hub is already running (1.6.43).\n")
    }

    /// A long history (20 × 60,000 characters, then one entry over 1 MiB)
    /// crosses a real control socket into the command's JSON output whole.
    func testLongHistoryCrossesTheRealSocketWhole() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhcli-" + UUID().uuidString.prefix(8).lowercased()).path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let socket = dir + "/control/voicehub.sock"
        let texts = (0..<20).map { String(repeating: Character(UnicodeScalar(UInt8(97 + $0))), count: 60_000) }
        let big = String(repeating: "é", count: 700_000)
        func entry(_ text: String, _ index: Int) -> JSONValue {
            ["index": .int(index), "id": .string(UUID().uuidString.lowercased()), "date": "2026-10-04T08:00:00Z",
             "text": .string(text), "chars": .int(text.count)]
        }
        let server = ControlServer(socketPath: socket) { incoming, reply in
            switch incoming.request.cmd {
            case "history.list": reply.succeed(["entries": .array(texts.enumerated().map { entry($1, $0 + 1) })])
            case "history.show": reply.succeed(["entry": entry(big, 1)])
            default: reply.fail(.unknownCommand, "unexpected \(incoming.request.cmd)")
            }
        }
        try server.start()
        defer { server.stop() }
        let console = RecordingConsole()
        let runner = CLIRunner(environment: ["VOICEHUB_CONTROL_SOCKET": socket], console: console,
                               system: FakeSystem(), http: FakeHTTP(),
                               makeControl: { ControlClient(socketPath: $0) })
        XCTAssertEqual(runner.run(["--json", "history", "list"]), 0, console.err)
        let listed = try JSONValue.decode(Data(console.out.utf8))
        XCTAssertEqual(listed["entries"]?.arrayValue?.map { $0["text"]?.stringValue ?? "" }, texts)
        console.out = ""
        XCTAssertEqual(runner.run(["--json", "history", "show", "1"]), 0, console.err)
        let shown = try JSONValue.decode(Data(console.out.utf8))
        XCTAssertEqual(shown["entry"]?["text"]?.stringValue, big)
    }
}

func plist(_ values: [String: String]) -> Data {
    (try? PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)) ?? Data()
}

/// The socket the command uses without overrides for the test home: the
/// app's Application Support folder on macOS (the candidate app has its own),
/// voice-hub-server's XDG data folder on Linux (no app bundles there).
private func defaultSocket(candidate: Bool) -> String {
    #if os(Linux)
    return "/tmp/vh-test-home/.local/share/voicehub/control/voicehub.sock"
    #else
    return "/tmp/vh-test-home/Library/Application Support/\(candidate ? "VoiceHubCandidate" : "VoiceHub")/control/voicehub.sock"
    #endif
}

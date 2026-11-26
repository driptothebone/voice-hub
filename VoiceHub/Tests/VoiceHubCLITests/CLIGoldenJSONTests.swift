import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `--json` output of every command against the app's real result shapes
/// (see `Fixtures`: copied from a running copy of the app and its handlers).
/// The expected strings are written out (sorted keys, compact), so a change
/// to the output shape fails here.
final class CLIGoldenJSONTests: XCTestCase {
    private var cli: CLIHarness!
    /// API job ids are upper-case UUIDs; dictation ids are lower-case.
    private let jobID = "521E008E-5E11-4B62-BCCA-9ADAEFC56460"
    private let dictationID = "6f1c2a4e-8e0b-4a55-9d53-0b1e2f3a4b5c"

    override func setUp() {
        super.setUp()
        cli = CLIHarness()
    }

    /// Runs `--json <arguments>` and checks stdout, the exit code and each
    /// control request ("cmd args").
    private func assertGolden(_ arguments: [String], replies: [String: JSONValue], expected: String,
                              requests: [String], code: Int32 = 0,
                              file: StaticString = #filePath, line: UInt = #line) {
        for (cmd, result) in replies { cli.control.replies[cmd] = result }
        let run = cli.run(["--json"] + arguments)
        XCTAssertEqual(run.out, expected + "\n", "\(arguments)", file: file, line: line)
        XCTAssertEqual(run.code, code, "\(arguments): \(run.err)", file: file, line: line)
        let sent = cli.control.sent.map { "\($0.request.cmd) \($0.request.args.encodedString())" }
        XCTAssertEqual(sent, requests, "\(arguments)", file: file, line: line)
    }

    /// The fixtures are the canonical text the command prints back, so the
    /// expected strings below can embed them.
    func testFixturesAreCanonicalText() {
        for json in [Fixtures.appInfoJSON, Fixtures.networkJSON, Fixtures.statusJSON, Fixtures.keyInfoJSON,
                     Fixtures.settingJSON, Fixtures.modelJSON, Fixtures.modelsListJSON, Fixtures.permissionsJSON,
                     Fixtures.doctorJSON, Fixtures.kokoroVerifiedJSON] {
            XCTAssertEqual(Fixtures.value(json).encodedString(), json)
        }
    }

    func testStatus() {
        assertGolden(["status"], replies: ["status": Fixtures.status],
                     expected: #"{"app":{"build":"1.6.43","pid":53519,"version":"1.6.43"},"dictation":{"failed":0,"held":1,"queued":0,"shortcut":"F16","shortcut_registered":true,"state":"idle"},"engines":{"kokoro":{"enabled":true,"ready":true,"selected":true,"voice":"Emma"},"piper":{"enabled":false,"ready":false,"selected":false,"voice":null},"whisper":{"enabled":true,"language":"en","model":"large-v3","model_installed":true,"ready":true}},"network":\#(Fixtures.networkJSON),"ok":true,"playback":"idle"}"#,
                     requests: ["status {}"])
    }

    func testStorageAndUpdateCheck() {
        assertGolden(["storage"], replies: ["storage": ["bytes": 12_288, "size": "12 KB", "path": "/tmp/vh/AppSupport",
                                                        "excludes": ["models", "whisper-runtime"]]],
                     expected: #"{"bytes":12288,"excludes":["models","whisper-runtime"],"ok":true,"path":"/tmp/vh/AppSupport","size":"12 KB"}"#,
                     requests: ["storage {}"])
        assertGolden(["update", "check"],
                     replies: ["update.check": ["outcome": "update_available", "checked": true, "current": "1.6.43",
                                                "latest": "1.7.0", "page": "https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0",
                                                "message": "Version 1.7.0 is available."]],
                     expected: #"{"checked":true,"current":"1.6.43","latest":"1.7.0","message":"Version 1.7.0 is available.","ok":true,"outcome":"update_available","page":"https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0"}"#,
                     requests: ["storage {}", "update.check {}"])
    }

    func testVoicesUseTheAPIPassthrough() {
        let voices: JSONValue = ["count": 1, "default": "River", "engine": "kokoro", "unavailable": [],
                                 "voices": [["gender": "female", "group": "American English", "id": "af_river",
                                             "installed": true, "locale": "en-US", "name": "River"]]]
        cli.control.bodies["api"] = voices.encoded()
        assertGolden(["voices"], replies: ["api": ["status": 200, "content_type": "application/json"]],
                     expected: #"{"count":1,"default":"River","engine":"kokoro","ok":true,"unavailable":[],"voices":[{"gender":"female","group":"American English","id":"af_river","installed":true,"locale":"en-US","name":"River"}]}"#,
                     requests: [#"api {"headers":{},"method":"GET","path":"/voices","query":{}}"#])
    }

    func testPiperVoices() {
        let list: JSONValue = ["voices": [["id": "af_river", "name": "River (Kokoro)"],
                                          ["id": "piper:en_US-ljspeech-high", "name": "en_US-ljspeech-high (Piper)"]]]
        cli.control.bodies["api"] = list.encoded()
        assertGolden(["voices", "--engine", "piper"], replies: ["api": ["status": 200, "content_type": "application/json"]],
                     expected: #"{"count":1,"engine":"piper","ok":true,"voices":[{"id":"en_US-ljspeech-high","name":"en_US-ljspeech-high"}]}"#,
                     requests: [#"api {"headers":{},"method":"GET","path":"/v1/audio/voices","query":{}}"#])
    }

    func testLanguages() {
        assertGolden(["languages"], replies: ["languages": ["dictation": [["code": "en", "name": "English"]],
                                                            "speech": [["locale": "en-US", "name": "American English", "voices": 20]]]],
                     expected: #"{"dictation":[{"code":"en","name":"English"}],"ok":true,"speech":[{"locale":"en-US","name":"American English","voices":20}]}"#,
                     requests: ["languages {}"])
    }

    /// Every file, however small, is an async job: the job id is known and
    /// printed before any wait.
    func testTranscribeIsAnAsyncJob() {
        cli.system.files["note.wav"] = Data([1, 2, 3, 4])
        let id = jobID
        cli.control.handler = { request, _ in
            switch request.args["path"]?.stringValue {
            case "/stt":
                return ControlReply(result: ["status": 202, "content_type": "application/json"],
                                    body: Data(#"{"engine":"whisper","id":"\#(id)","kind":"stt","state":"queued"}"#.utf8))
            case "/jobs/\(id)":
                return ControlReply(result: ["status": 200, "content_type": "application/json"],
                                    body: Data(#"{"elapsed_ms":3820,"engine":"whisper","id":"\#(id)","kind":"stt","state":"done","text":"hello world"}"#.utf8))
            default:
                throw ControlError(.notFound, "unexpected")
            }
        }
        assertGolden(["transcribe", "note.wav", "--language", "fr"], replies: [:],
                     expected: [#"{"bytes":4,"event":"progress","state":"uploading"}"#,
                                #"{"event":"progress","job_id":"\#(id)","state":"queued"}"#,
                                #"{"job_id":"\#(id)","ok":true,"text":"hello world"}"#].joined(separator: "\n"),
                     requests: [#"api {"headers":{"accept":"application/json","content-type":"application/octet-stream"},"method":"POST","path":"/stt","query":{"async":"1","language":"fr"}}"#,
                                #"api {"headers":{},"method":"GET","path":"/jobs/\#(id)","query":{}}"#])
        XCTAssertEqual(cli.control.sent.first?.body, Data([1, 2, 3, 4]))
        XCTAssertEqual(cli.control.sent.first?.request.bodyBytes, 4)
    }

    func testSpeak() {
        assertGolden(["speak", "Hello", "--voice", "Emma"],
                     replies: ["tts.speak": ["speaking": true, "engine": "kokoro", "voice": "Emma"]],
                     expected: #"{"engine":"kokoro","ok":true,"speaking":true,"voice":"Emma"}"#,
                     requests: [#"tts.speak {"text":"Hello","voice":"Emma"}"#])
    }

    func testSpeakOut() {
        cli.control.bodies["api"] = Fixtures.wav
        assertGolden(["speak", "Hello", "--out", "hello.wav"],
                     replies: ["api": ["status": 200, "content_type": "audio/wav"]],
                     expected: #"{"bytes":40,"ok":true,"out":"hello.wav"}"#,
                     requests: [#"api {"headers":{"accept":"audio/wav","content-type":"application/json"},"method":"POST","path":"/tts","query":{}}"#])
        XCTAssertEqual(cli.control.sent.first?.body, Data(#"{"engine":"kokoro","text":"Hello"}"#.utf8))
        XCTAssertEqual(cli.system.files["hello.wav"], Fixtures.wav)
    }

    func testPlayback() {
        assertGolden(["playback", "pause"], replies: ["tts.pause": ["state": "paused"]],
                     expected: #"{"ok":true,"state":"paused"}"#, requests: ["tts.pause {}"])
        cli = CLIHarness()
        assertGolden(["playback", "stop"], replies: ["tts.stop": ["stopped": true]],
                     expected: #"{"ok":true,"stopped":true}"#, requests: ["tts.stop {}"])
    }

    func testDictation() {
        let id = dictationID
        assertGolden(["dictation", "start"], replies: ["dictation.start": ["state": "recording"]],
                     expected: #"{"ok":true,"state":"recording"}"#, requests: ["dictation.start {}"])
        cli = CLIHarness()
        assertGolden(["dictation", "stop"], replies: ["dictation.stop": ["job_id": .string(id), "state": "queued"]],
                     expected: #"{"job_id":"\#(id)","ok":true,"state":"queued"}"#,
                     requests: [#"dictation.stop {"insert":false,"wait":false}"#])
        cli = CLIHarness()
        cli.control.events["dictation.stop"] = [
            ControlEvent(id: "r", event: "state", data: ["job_id": .string(id), "state": "queued"]),
            ControlEvent(id: "r", event: "state", data: ["job_id": .string(id), "state": "transcribing"]),
        ]
        assertGolden(["dictation", "stop", "--insert", "--wait"],
                     replies: ["dictation.stop": ["job_id": .string(id), "text": "hi", "delivery": "pasted", "reason": nil]],
                     expected: [#"{"event":"progress","job_id":"\#(id)","state":"queued"}"#,
                                #"{"event":"progress","job_id":"\#(id)","state":"transcribing"}"#,
                                #"{"delivery":"pasted","job_id":"\#(id)","ok":true,"reason":null,"text":"hi"}"#].joined(separator: "\n"),
                     requests: [#"dictation.stop {"insert":true,"wait":true}"#])
        cli = CLIHarness()
        assertGolden(["dictation", "toggle"], replies: ["dictation.toggle": ["state": "queued", "job_id": .string(id)]],
                     expected: #"{"job_id":"\#(id)","ok":true,"state":"queued"}"#, requests: ["dictation.toggle {}"])
        cli = CLIHarness()
        assertGolden(["--yes", "dictation", "cancel"], replies: ["dictation.cancel": ["cancelled": 2]],
                     expected: #"{"cancelled":2,"ok":true}"#, requests: [#"dictation.cancel {"confirm":true}"#])
        cli = CLIHarness()
        assertGolden(["dictation", "insert-last"],
                     replies: ["dictation.insert_last": ["outcome": "pasted", "reason": nil, "target": "TextEdit"]],
                     expected: #"{"ok":true,"outcome":"pasted","reason":null,"target":"TextEdit"}"#,
                     requests: ["dictation.insert_last {}"])
    }

    func testHistory() {
        let id = dictationID
        let entry: JSONValue = ["index": 1, "id": .string(id), "date": "2026-10-03T18:00:00Z", "text": "Hello there", "chars": 11]
        assertGolden(["history", "list", "--limit", "1"], replies: ["history.list": ["entries": [entry]]],
                     expected: #"{"entries":[{"chars":11,"date":"2026-10-03T18:00:00Z","id":"\#(id)","index":1,"text":"Hello there"}],"ok":true}"#,
                     requests: [#"history.list {"limit":1}"#])
        cli = CLIHarness()
        assertGolden(["history", "show", "1"], replies: ["history.show": ["entry": entry]],
                     expected: #"{"entry":{"chars":11,"date":"2026-10-03T18:00:00Z","id":"\#(id)","index":1,"text":"Hello there"},"ok":true}"#,
                     requests: [#"history.show {"index":1}"#])
        cli = CLIHarness()
        assertGolden(["history", "copy", "2"], replies: ["history.copy": ["copied": true, "chars": 11]],
                     expected: #"{"chars":11,"copied":true,"ok":true}"#, requests: [#"history.copy {"index":2}"#])
        cli = CLIHarness()
        assertGolden(["history", "copy-last"], replies: ["history.copy_last": ["copied": true, "chars": 11]],
                     expected: #"{"chars":11,"copied":true,"ok":true}"#, requests: ["history.copy_last {}"])
        cli = CLIHarness()
        assertGolden(["history", "clear", "--yes"], replies: ["history.clear": ["cleared": 0]],
                     expected: #"{"cleared":0,"ok":true}"#, requests: [#"history.clear {"confirm":true}"#])
    }

    func testJobs() {
        let id = dictationID
        let failed: JSONValue = ["id": .string(id), "state": "failed", "created_at": "2026-10-03T18:00:00Z", "target": "Safari",
                                 "needs_insert": false, "retryable": true, "error": "audio decode failed", "chars": nil,
                                 "insertion": "paste"]
        assertGolden(["jobs", "list"], replies: ["jobs.list": ["jobs": [failed]]],
                     expected: #"{"jobs":[{"chars":null,"created_at":"2026-10-03T18:00:00Z","error":"audio decode failed","id":"\#(id)","insertion":"paste","needs_insert":false,"retryable":true,"state":"failed","target":"Safari"}],"ok":true}"#,
                     requests: ["jobs.list {}"])
        cli = CLIHarness()
        var queued = failed.objectValue!
        queued["state"] = "queued"
        queued["error"] = .null
        queued["retryable"] = false
        assertGolden(["jobs", "retry", id], replies: ["jobs.retry": ["job": .object(queued)]],
                     expected: #"{"job":{"chars":null,"created_at":"2026-10-03T18:00:00Z","error":null,"id":"\#(id)","insertion":"paste","needs_insert":false,"retryable":false,"state":"queued","target":"Safari"},"ok":true}"#,
                     requests: [#"jobs.retry {"id":"\#(id)"}"#])
        cli = CLIHarness()
        assertGolden(["-y", "jobs", "discard", id], replies: ["jobs.discard": ["discarded": true]],
                     expected: #"{"discarded":true,"ok":true}"#, requests: [#"jobs.discard {"confirm":true,"id":"\#(id)"}"#])
        cli = CLIHarness()
        assertGolden(["jobs", "insert", id], replies: ["jobs.insert": ["outcome": "held", "reason": "Safari is not in front"]],
                     expected: #"{"ok":true,"outcome":"held","reason":"Safari is not in front"}"#,
                     requests: [#"jobs.insert {"id":"\#(id)"}"#])
    }

    func testModels() {
        assertGolden(["models", "list"], replies: ["models.list": Fixtures.modelsList],
                     expected: Fixtures.modelsListJSON.replacingOccurrences(of: #","selected_stt":"#, with: #","ok":true,"selected_stt":"#),
                     requests: ["models.list {}"])
        cli = CLIHarness()
        cli.control.events["models.install"] = [
            ControlEvent(id: "r", event: "progress", data: ["model": "large-v3", "bytes": 1_000, "total": 4_000, "phase": "download"]),
            ControlEvent(id: "r", event: "progress", data: ["model": "large-v3", "bytes": 4_000, "total": 4_000, "phase": "download"]),
        ]
        assertGolden(["models", "download", "large-v3"],
                     replies: ["models.install": ["model": "large-v3", "outcome": "downloaded"]],
                     expected: [#"{"bytes":1000,"event":"progress","model":"large-v3","phase":"download","total":4000}"#,
                                #"{"bytes":4000,"event":"progress","model":"large-v3","phase":"download","total":4000}"#,
                                #"{"model":"large-v3","ok":true,"outcome":"downloaded"}"#].joined(separator: "\n"),
                     requests: [#"models.install {"mode":"download","model":"large-v3"}"#])
        XCTAssertNil(cli.control.sent.first?.timeout, "downloads have no client timeout")
        cli = CLIHarness()
        assertGolden(["models", "repair", "large-v3"],
                     replies: ["models.install": ["model": "large-v3", "outcome": "verified_existing"]],
                     expected: #"{"model":"large-v3","ok":true,"outcome":"verified_existing"}"#,
                     requests: [#"models.install {"mode":"repair","model":"large-v3"}"#])
        cli = CLIHarness()
        let sha = "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2"
        cli.control.events["models.verify"] = [ControlEvent(id: "r", event: "progress",
                                                            data: ["model": "large-v3", "bytes": 5, "total": 10, "phase": "verify"])]
        assertGolden(["models", "verify", "large-v3"],
                     replies: ["models.verify": ["model": "large-v3", "verified": true, "sha256": .string(sha),
                                                 "assets": [["id": "whisper-large-v3", "sha256": .string(sha)]]]],
                     expected: #"{"bytes":5,"event":"progress","model":"large-v3","phase":"verify","total":10}"# + "\n"
                        + #"{"assets":[{"id":"whisper-large-v3","sha256":"\#(sha)"}],"model":"large-v3","ok":true,"sha256":"\#(sha)","verified":true}"#,
                     requests: [#"models.verify {"model":"large-v3"}"#])
        cli = CLIHarness()
        assertGolden(["models", "verify", "kokoro"], replies: ["models.verify": Fixtures.value(Fixtures.kokoroVerifiedJSON)],
                     expected: Fixtures.kokoroVerifiedJSON.replacingOccurrences(of: #""model":"kokoro","#, with: #""model":"kokoro","ok":true,"#),
                     requests: [#"models.verify {"model":"kokoro"}"#])
        cli = CLIHarness()
        assertGolden(["--yes", "models", "remove", "large-v3-turbo"],
                     replies: ["models.remove": ["model": "large-v3-turbo", "removed": true, "freed_bytes": 1_624_555_275, "selection": "large-v3"]],
                     expected: #"{"freed_bytes":1624555275,"model":"large-v3-turbo","ok":true,"removed":true,"selection":"large-v3"}"#,
                     requests: [#"models.remove {"confirm":true,"model":"large-v3-turbo"}"#])
        cli = CLIHarness()
        assertGolden(["models", "enable", "piper"], replies: ["models.enable": ["engine": "piper", "enabled": true]],
                     expected: #"{"enabled":true,"engine":"piper","ok":true}"#,
                     requests: [#"models.enable {"enabled":true,"engine":"piper"}"#])
        cli = CLIHarness()
        assertGolden(["models", "disable", "piper"], replies: ["models.enable": ["engine": "piper", "enabled": false]],
                     expected: #"{"enabled":false,"engine":"piper","ok":true}"#,
                     requests: [#"models.enable {"enabled":false,"engine":"piper"}"#])
    }

    func testSettingsAndAudio() {
        assertGolden(["settings", "list"], replies: ["settings.list": ["settings": [Fixtures.setting]]],
                     expected: #"{"ok":true,"settings":[\#(Fixtures.settingJSON)]}"#,
                     requests: ["settings.list {}"])
        cli = CLIHarness()
        assertGolden(["settings", "get", "tts.speed"], replies: ["settings.get": ["setting": Fixtures.setting]],
                     expected: #"{"ok":true,"setting":\#(Fixtures.settingJSON)}"#,
                     requests: [#"settings.get {"key":"tts.speed"}"#])
        cli = CLIHarness()
        assertGolden(["settings", "set", "tts.speed", "1.25"],
                     replies: ["settings.set": ["setting": Fixtures.setting, "changed": true]],
                     expected: #"{"changed":true,"ok":true,"setting":\#(Fixtures.settingJSON)}"#,
                     requests: [#"settings.set {"key":"tts.speed","value":"1.25"}"#])
        cli = CLIHarness()
        let devices: JSONValue = [
            "inputs": [["uid": "BuiltInMicrophoneDevice", "name": "MacBook Pro Microphone", "selected": false, "default": true]],
            "outputs": [["uid": "BuiltInSpeakerDevice", "name": "MacBook Pro Speakers", "selected": false, "default": true]],
            "microphone": "automatic", "speaker": "system",
        ]
        assertGolden(["audio", "devices"], replies: ["audio.devices": devices],
                     expected: #"{"inputs":[{"default":true,"name":"MacBook Pro Microphone","selected":false,"uid":"BuiltInMicrophoneDevice"}],"microphone":"automatic","ok":true,"outputs":[{"default":true,"name":"MacBook Pro Speakers","selected":false,"uid":"BuiltInSpeakerDevice"}],"speaker":"system"}"#,
                     requests: ["audio.devices {}"])
    }

    func testNetwork() {
        let withOK = Fixtures.networkJSON.replacingOccurrences(of: #","port":"#, with: #","ok":true,"port":"#)
        assertGolden(["network", "status"], replies: ["network.status": Fixtures.network],
                     expected: withOK, requests: ["network.status {}"])
        cli = CLIHarness()
        let lan = Fixtures.value(#"{"allowed":null,"applies":"live","default":false,"description":"Settings → Local API Server → Local network (Wi-Fi/LAN). Lets devices on your local network use the API. They need an API key; without a usable key the listener stays on this Mac.","key":"network.lan","max":null,"min":null,"section":"Local API Server","step":null,"title":"Local network (Wi-Fi/LAN)","type":"bool","value":true}"#)
        assertGolden(["--yes", "network", "lan", "on"],
                     replies: ["settings.set": ["setting": lan, "changed": true], "network.status": Fixtures.network],
                     expected: Fixtures.networkJSON
                        .replacingOccurrences(of: #","keys":"#, with: #","changed":true,"keys":"#)
                        .replacingOccurrences(of: #","port":"#, with: #","ok":true,"port":"#),
                     requests: [#"settings.set {"confirm":true,"key":"network.lan","value":"on"}"#, "network.status {}"])
        for (arguments, request) in [(["network", "api", "off"], #"{"key":"network.api","value":"off"}"#),
                                     (["--yes", "network", "tailscale", "on"], #"{"confirm":true,"key":"network.tailscale","value":"on"}"#),
                                     (["network", "port", "8790"], #"{"key":"network.port","value":"8790"}"#),
                                     (["network", "require-key", "on"], #"{"key":"network.require_key_local","value":"on"}"#)] {
            cli = CLIHarness()
            cli.control.replies = ["settings.set": ["setting": lan, "changed": false], "network.status": Fixtures.network]
            XCTAssertEqual(cli.run(["--json"] + arguments).code, 0)
            XCTAssertEqual(cli.control.args(0), request)
            XCTAssertEqual(cli.control.commands, ["settings.set", "network.status"], "a ready listener needs no second look")
        }
        cli = CLIHarness()
        let log: JSONValue = ["entries": [
            ["time": "2026-10-03T18:00:00Z", "client_ip": "100.64.0.9", "network": "tailscale", "method": "POST",
             "route": "/stt", "status": 200, "duration_ms": 812, "key": "desk-pi", "auth": "key"],
            ["time": "2026-10-03T18:00:01Z", "client_ip": "127.0.0.1", "network": "loopback", "method": "POST",
             "route": "/stt", "status": 200, "duration_ms": 3820, "key": "desk-pi", "auth": "local"],
        ]]
        assertGolden(["network", "access-log", "--limit", "2"], replies: ["network.access_log": log],
                     expected: #"{"entries":[{"auth":"key","client_ip":"100.64.0.9","duration_ms":812,"key":"desk-pi","method":"POST","network":"tailscale","route":"/stt","status":200,"time":"2026-10-03T18:00:00Z"},{"auth":"local","client_ip":"127.0.0.1","duration_ms":3820,"key":"desk-pi","method":"POST","network":"loopback","route":"/stt","status":200,"time":"2026-10-03T18:00:01Z"}],"ok":true}"#,
                     requests: [#"network.access_log {"limit":2}"#])
    }

    func testKeys() {
        assertGolden(["keys", "list"], replies: ["keys.list": ["keys": [Fixtures.keyInfo]]],
                     expected: #"{"keys":[\#(Fixtures.keyInfoJSON)],"ok":true}"#,
                     requests: ["keys.list {}"])
        cli = CLIHarness()
        var created = Fixtures.keyInfo.objectValue!
        created["expires_at"] = "2026-11-02T18:00:00Z"
        assertGolden(["--yes", "keys", "create", "desk-pi", "--scope", "stt", "--expires", "30d"],
                     replies: ["keys.create": ["key": .object(created), "secret": "vhk_3f9a1c2e_exampleSecretNotRealExampleSecretNotRea"]],
                     expected: #"{"key":{"created_at":"2026-10-03T18:00:00Z","ephemeral":false,"expires_at":"2026-11-02T18:00:00Z","id":"3f9a1c2e","last_client":null,"last_used_at":null,"legacy":false,"name":"desk-pi","revoked_at":null,"scopes":["stt"],"status":"active"},"ok":true,"secret":"vhk_3f9a1c2e_exampleSecretNotRealExampleSecretNotRea"}"#,
                     requests: [#"keys.create {"confirm":true,"expires_at":"2026-11-02T18:00:00Z","name":"desk-pi","scopes":["stt"]}"#])
        cli = CLIHarness()
        var revoked = Fixtures.keyInfo.objectValue!
        revoked["status"] = "revoked"
        revoked["revoked_at"] = "2026-10-03T18:00:00Z"
        assertGolden(["--yes", "keys", "revoke", "desk-pi"], replies: ["keys.revoke": ["key": .object(revoked)]],
                     expected: #"{"key":{"created_at":"2026-10-03T18:00:00Z","ephemeral":false,"expires_at":null,"id":"3f9a1c2e","last_client":null,"last_used_at":null,"legacy":false,"name":"desk-pi","revoked_at":"2026-10-03T18:00:00Z","scopes":["stt"],"status":"revoked"},"ok":true}"#,
                     requests: [#"keys.revoke {"confirm":true,"key":"desk-pi"}"#])
        cli = CLIHarness()
        var renamed = Fixtures.keyInfo.objectValue!
        renamed["name"] = "kitchen-pi"
        assertGolden(["keys", "rename", "desk-pi", "kitchen-pi"], replies: ["keys.rename": ["key": .object(renamed)]],
                     expected: #"{"key":{"created_at":"2026-10-03T18:00:00Z","ephemeral":false,"expires_at":null,"id":"3f9a1c2e","last_client":null,"last_used_at":null,"legacy":false,"name":"kitchen-pi","revoked_at":null,"scopes":["stt"],"status":"active"},"ok":true}"#,
                     requests: [#"keys.rename {"key":"desk-pi","name":"kitchen-pi"}"#])
    }

    func testAppAndDoctorAndVersion() {
        assertGolden(["app", "info"], replies: ["app.info": Fixtures.appInfo],
                     expected: #"{"app":"Voice Hub","build":"1.6.43","bundle_id":"com.driptothebone.voicehub","control_protocol":1,"ok":true,"pid":53519,"version":"1.6.43"}"#,
                     requests: ["app.info {}"])
        cli = CLIHarness()
        assertGolden(["app", "launch"], replies: ["app.info": Fixtures.appInfo],
                     expected: #"{"app":"Voice Hub","build":"1.6.43","bundle_id":"com.driptothebone.voicehub","control_protocol":1,"launched":false,"ok":true,"pid":53519,"version":"1.6.43"}"#,
                     requests: ["app.info {}"])
        XCTAssertTrue(cli.system.runs.isEmpty, "an app that already answers is not opened again")
        cli = CLIHarness()
        assertGolden(["app", "quit"], replies: ["app.quit": ["quitting": true]],
                     expected: #"{"ok":true,"running":false,"was_running":true}"#, requests: ["app.quit {}"])
        cli = CLIHarness()
        cli.http.routes["GET /health"] = jsonBody(["status": "ok"])
        cli.http.routes["GET /voices"] = jsonBody(["voices": []])
        assertGolden(["doctor"], replies: ["doctor": Fixtures.doctor],
                     expected: #"{"app":{"build":"1.6.43","bundle_id":"com.driptothebone.voicehub","running":true,"version":"1.6.43"},"dictation":{"registered":true,"shortcut":"F16","whisper_enabled":true},"issues":[],"models":\#(Fixtures.modelsListJSON),"network":\#(Fixtures.networkJSON),"ok":true,"permissions":\#(Fixtures.permissionsJSON),"probe":{"address":"127.0.0.1:8788","health":{"ok":true,"status":200},"voices":{"ok":true,"status":200}}}"#,
                     requests: ["doctor {}"])
        cli = CLIHarness()
        assertGolden(["--version"], replies: [:], expected: #"{"development_build":true,"ok":true,"version":null}"#, requests: [])
        cli = CLIHarness()
        let help = cli.run(["--json", "help", "models", "verify"])
        XCTAssertEqual(help.code, 0)
        let object = try? JSONValue.decode(Data(help.out.utf8))
        XCTAssertEqual(object?["ok"], true)
        XCTAssertEqual(object?["command"], "models verify")
        XCTAssertEqual(object?["help"]?.stringValue?.hasPrefix("Usage: voice-hub models verify <id>"), true)
    }

    func testModelsCancel() {
        assertGolden(["models", "cancel"],
                     replies: ["models.cancel": ["cancelled": true, "model": "large-v3", "operation": "download"]],
                     expected: #"{"cancelled":true,"model":"large-v3","ok":true,"operation":"download"}"#,
                     requests: ["models.cancel {}"])
        cli = CLIHarness()
        cli.control.errors["models.cancel"] = ControlError(.notFound, "No model download or check is running.",
                                                           hint: "See the models with: voice-hub models list")
        assertGolden(["models", "cancel"], replies: [:],
                     expected: #"{"error":{"code":"not_found","hint":"See the models with: voice-hub models list","message":"No model download or check is running."},"ok":false}"#,
                     requests: ["models.cancel {}"], code: 5)
    }

    /// `transcribe --job <id>` only follows a job sent earlier: no upload.
    func testTranscribeJobFetchesAnEarlierJob() {
        let id = jobID
        cli.control.handler = { request, _ in
            guard request.args["path"]?.stringValue == "/jobs/\(id)" else { throw ControlError(.notFound, "unexpected") }
            return ControlReply(result: ["status": 200, "content_type": "application/json"],
                                body: Data(#"{"elapsed_ms":3820,"engine":"whisper","id":"\#(id)","kind":"stt","state":"done","text":"hello world"}"#.utf8))
        }
        assertGolden(["transcribe", "--job", id], replies: [:],
                     expected: #"{"job_id":"\#(id)","ok":true,"text":"hello world"}"#,
                     requests: [#"api {"headers":{},"method":"GET","path":"/jobs/\#(id)","query":{}}"#])
        cli = CLIHarness()
        cli.control.handler = { _, _ in
            ControlReply(result: ["status": 404, "content_type": "application/json"],
                         body: Data(#"{"error":"unknown job","state":"unknown"}"#.utf8))
        }
        assertGolden(["transcribe", "--job", id], replies: [:],
                     expected: #"{"error":{"code":"not_found","details":{"job_id":"\#(id)"},"hint":"Transcribe the file again.","message":"Voice Hub has no transcription job \#(id). It keeps a finished result for 5 minutes and forgets its jobs when it quits."},"ok":false}"#,
                     requests: [#"api {"headers":{},"method":"GET","path":"/jobs/\#(id)","query":{}}"#], code: 5)
    }

    func testErrorsAreJSONWithTheDocumentedExitCodes() {
        cli.control.running = false
        assertGolden(["settings", "list"], replies: [:],
                     expected: #"{"error":{"code":"not_running","hint":"Start it with: voice-hub app launch (or add --launch to this command).","message":"Voice Hub is not running."},"ok":false}"#,
                     requests: ["settings.list {}"], code: 3)
        cli = CLIHarness()
        cli.control.errors["settings.get"] = ControlError(.notFound, "There is no setting called x.", hint: "List them with: voice-hub settings list",
                                                          details: ["available": ["tts.speed"]])
        assertGolden(["settings", "get", "x"], replies: [:],
                     expected: #"{"error":{"code":"not_found","details":{"available":["tts.speed"]},"hint":"List them with: voice-hub settings list","message":"There is no setting called x."},"ok":false}"#,
                     requests: [#"settings.get {"key":"x"}"#], code: 5)
        cli = CLIHarness()
        assertGolden(["history", "clear"], replies: [:],
                     expected: #"{"error":{"code":"confirmation_required","hint":"Run the command again with --yes.","message":"This permanently deletes every saved transcript. Add --yes to confirm."},"ok":false}"#,
                     requests: [], code: 6)
        cli = CLIHarness()
        assertGolden(["status", "--frob"], replies: [:],
                     expected: #"{"error":{"code":"bad_request","hint":"Run voice-hub --help. Put -- before text that starts with a dash.","message":"Unknown option --frob."},"ok":false}"#,
                     requests: [], code: 2)
    }
}

import XCTest
@testable import VoiceCore

/// A speech server client against a fake Voice Hub server on loopback (issue #51).
final class SpeechServerClientTests: XCTestCase {
    private let key = "vhk_test0001_fakeSecretForTestsOnly0123456789"
    private let fast = ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05)
    private var server: FakeSpeechServer?
    private var scratch: [URL] = []

    override func tearDown() {
        server?.stop()
        server = nil
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        super.tearDown()
    }

    private func client(limits: ServerTimeLimits? = nil,
                        _ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer) throws -> SpeechServerClient {
        let fake = try FakeSpeechServer(handler: handler)
        server = fake
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
        return SpeechServerClient(endpoint: endpoint, key: key, limits: limits ?? fast)
    }

    private func recording(_ bytes: Data = Data("RIFF-fake-wav-bytes".utf8)) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gx-client-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(folder)
        let file = folder.appendingPathComponent("clip.wav")
        try bytes.write(to: file)
        return file
    }

    private func error(_ work: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) -> SpeechServerError? {
        do {
            try work()
            XCTFail("expected a SpeechServerError", file: file, line: line)
            return nil
        } catch let error as SpeechServerError {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    private func job(_ id: String, _ state: String, extra: [String: Any] = [:]) -> FakeSpeechServer.Answer {
        var body: [String: Any] = ["id": id, "state": state]
        body.merge(extra) { _, new in new }
        return FakeSpeechServer.json(200, body)
    }

    // MARK: Happy paths

    func testHealthReadsEnginesAndSendsTheKeyWithoutAnOrigin() throws {
        let gx = try client { _ in
            FakeSpeechServer.json(200, ["status": "ok", "app": "Voice Hub", "version": "1.6.52",
                                    "whisper": true, "kokoro": true, "piper": false])
        }
        let health = try gx.health()
        XCTAssertEqual(health, ServerHealth(status: "ok", version: "1.6.52", whisper: true, kokoro: true, piper: false))

        let request = try XCTUnwrap(server?.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/health")
        XCTAssertEqual(request.headers["authorization"], "Bearer \(key)")
        XCTAssertNil(request.headers["origin"], "the server refuses every request with an Origin")
        XCTAssertNil(request.headers["x-voice-hub-token"])
        // The server checks Host: numeric address plus the listener port.
        XCTAssertEqual(request.headers["host"], "127.0.0.1:\(server!.port)")
    }

    func testVoicesReadsTheKokoroCatalog() throws {
        let gx = try client { _ in
            FakeSpeechServer.json(200, ["engine": "kokoro", "default": "River", "count": 2,
                                    "voices": [["name": "River", "id": "af_river", "locale": "en-US"],
                                               ["name": "Emma", "id": "bf_emma"]],
                                    "unavailable": []])
        }
        let list = try gx.voices(engine: nil)
        XCTAssertEqual(list, ServerVoiceList(engine: "kokoro", defaultVoice: "River",
                                         voices: [ServerVoice(id: "af_river", name: "River"),
                                                  ServerVoice(id: "bf_emma", name: "Emma")]))
        XCTAssertEqual(server?.requests.first?.query, [:])

        _ = try? gx.voices(engine: "piper")
        XCTAssertEqual(server?.requests.last?.query, ["engine": "piper"])
    }

    func testTranscribeSubmitsAnAsyncJobPollsItAndReturnsTheText() throws {
        let audio = Data((0..<4096).map { UInt8($0 % 251) })
        let polls = ServerPollCounter()
        let gx = try client { request in
            switch (request.method, request.path) {
            case ("POST", "/stt"):
                return FakeSpeechServer.json(202, ["id": "job-1", "state": "queued", "kind": "stt", "engine": "whisper"])
            case ("GET", "/jobs/job-1"):
                return polls.next() < 2
                    ? self.job("job-1", "running")
                    : self.job("job-1", "done", extra: ["kind": "stt", "text": "hello from the server", "elapsed_ms": 812])
            default:
                return FakeSpeechServer.json(404, ["error": "not found"])
            }
        }
        let transcript = try gx.transcribe(audioFile: try recording(audio), model: "large-v3", language: "en", budget: 5)
        XCTAssertEqual(transcript, ServerTranscript(text: "hello from the server", jobID: "job-1", elapsedMs: 812))

        let requests = try XCTUnwrap(server?.requests)
        let submit = try XCTUnwrap(requests.first)
        XCTAssertEqual(submit.path, "/stt")
        XCTAssertEqual(submit.query, ["async": "1", "model": "large-v3", "language": "en"])
        XCTAssertEqual(submit.body, audio, "the recording is sent byte for byte")
        XCTAssertEqual(submit.headers["content-length"], "\(audio.count)")
        XCTAssertEqual(submit.headers["content-type"], "application/octet-stream")
        XCTAssertEqual(submit.headers["authorization"], "Bearer \(key)")
        XCTAssertEqual(requests.filter { $0.path == "/jobs/job-1" }.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.headers["authorization"] == "Bearer \(key)" })
    }

    func testTranscribeLeavesModelAndLanguageToTheServerWhenNotGiven() throws {
        let gx = try client { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-2", "state": "queued"])
                : self.job("job-2", "done", extra: ["text": ""])
        }
        let transcript = try gx.transcribe(audioFile: try recording(), budget: 5)
        XCTAssertEqual(transcript.text, "", "an empty transcript is a result, not an error")
        XCTAssertEqual(server?.requests.first?.query, ["async": "1"])
    }

    func testSynthesizeSubmitsJSONPollsAndDownloadsTheAudio() throws {
        let wav = ServerAudioFixtures.pcmWAV
        let gx = try client { request in
            switch (request.method, request.path) {
            case ("POST", "/tts"):
                return FakeSpeechServer.json(202, ["id": "job-3", "state": "queued", "kind": "tts", "engine": "kokoro"])
            case ("GET", "/jobs/job-3"):
                return self.job("job-3", "done", extra: ["result_url": "/jobs/job-3/result", "format": "wav"])
            case ("GET", "/jobs/job-3/result"):
                return .reply(status: 200, contentType: "audio/wav", body: wav)
            default:
                return FakeSpeechServer.json(404, ["error": "not found"])
            }
        }
        let speech = try gx.synthesize(ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: "River"), budget: 5)
        XCTAssertEqual(speech, ServerSynthesizedAudio(audio: wav, contentType: "audio/wav", jobID: "job-3"))

        let submit = try XCTUnwrap(server?.requests.first)
        XCTAssertEqual(submit.headers["content-type"], "application/json")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: submit.body) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "Hello")
        XCTAssertEqual(body["engine"] as? String, "kokoro")
        XCTAssertEqual(body["voice"] as? String, "River")
        XCTAssertEqual(body["async"] as? Bool, true)
        XCTAssertNil(body["format"], "an omitted format is left to the server")
    }

    func testJobPollReadsTheDocumentedFields() throws {
        let gx = try client { _ in
            self.job("job-4", "queued", extra: ["kind": "stt", "engine": "whisper", "queue_position": 3])
        }
        XCTAssertEqual(try gx.job(id: "job-4"),
                       ServerJob(id: "job-4", kind: "stt", engine: "whisper", state: .queued, text: nil, error: nil,
                             queuePosition: 3, elapsedMs: nil))
        XCTAssertEqual(error { _ = try gx.job(id: "../settings") }, .badResponse(detail: "invalid job id"))
        XCTAssertEqual(server?.requests.count, 1, "an unsafe id is never sent")
    }

    // MARK: HTTP errors

    func testStatusCodesBecomeTypedErrors() throws {
        let answers: [(FakeSpeechServer.Answer, SpeechServerError)] = [
            (FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "invalid_key"]), .unauthorized(reason: "invalid_key")),
            (FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "revoked_key"]), .unauthorized(reason: "revoked_key")),
            (FakeSpeechServer.json(403, ["error": "forbidden", "reason": "missing_scope", "required_scope": "stt"]),
             .forbidden(reason: "missing_scope")),
            (FakeSpeechServer.json(403, ["error": "unsupported Host"]), .forbidden(reason: nil)),
            (FakeSpeechServer.json(503, ["error": "whisper disabled"]), .unavailable(message: nil)),
            (FakeSpeechServer.json(503, ["error": "job queue full"]), .unavailable(message: nil)),
            (FakeSpeechServer.json(400, ["error": "unknown model", "model": "huge"]),
             .serverError(status: 400, message: nil)),
            (FakeSpeechServer.json(408, ["error": "request timeout"]), .timeout),
            (.reply(status: 500, contentType: "text/plain", body: Data("boom".utf8)),
             .serverError(status: 500, message: nil)),
        ]
        for (answer, expected) in answers {
            let gx = try client { _ in answer }
            XCTAssertEqual(error { _ = try gx.transcribe(audioFile: try recording(), budget: 5) }, expected)
            server?.stop()
        }
    }

    func testAnswersThatAreNotTheDocumentedShapeAreBadResponses() throws {
        let answers: [FakeSpeechServer.Answer] = [
            .reply(status: 202, contentType: "text/html", body: Data("<html>".utf8)),
            FakeSpeechServer.json(202, ["state": "queued"]),                       // no id
            FakeSpeechServer.json(202, ["id": "job-5", "state": "paused"]),         // unknown state
            FakeSpeechServer.json(202, ["id": "../../etc", "state": "queued"]),     // unsafe id
            FakeSpeechServer.json(201, ["id": "job-5", "state": "queued"]),          // undocumented status
        ]
        for answer in answers {
            let gx = try client { _ in answer }
            let failure = error { _ = try gx.transcribe(audioFile: try recording(), budget: 5) }
            XCTAssertEqual(failure?.reason, "bad_response", "\(String(describing: failure))")
            server?.stop()
        }
        let gx = try client { _ in FakeSpeechServer.json(200, ["app": "Voice Hub"]) }
        XCTAssertEqual(error { _ = try gx.health() }?.reason, "bad_response")
    }

    func testAFailedJobIsJobFailedWithoutTheServersText() throws {
        let gx = try client { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-6", "state": "queued"])
                : self.job("job-6", "failed", extra: ["error": "audio decode failed"])
        }
        XCTAssertEqual(error { _ = try gx.transcribe(audioFile: try recording(), budget: 5) },
                       .jobFailed(message: nil))
    }

    func testTTSResultThatIsNotAudioIsABadResponse() throws {
        let gx = try client { request in
            switch request.path {
            case "/tts": return FakeSpeechServer.json(202, ["id": "job-7", "state": "queued"])
            case "/jobs/job-7": return self.job("job-7", "done")
            default: return FakeSpeechServer.json(200, ["error": "no result"])
            }
        }
        XCTAssertEqual(error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi"), budget: 5) }?.reason, "bad_response")
    }

    // MARK: Never wait on a dead or slow server

    func testNothingListeningIsUnreachableAtOnce() throws {
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let gx = SpeechServerClient(endpoint: endpoint, key: key, limits: .standard)
        let started = Date()
        XCTAssertEqual(error { _ = try gx.health() }, .unreachable)
        XCTAssertEqual(error { _ = try gx.transcribe(audioFile: try recording(), budget: 60) }, .unreachable)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "a refused connection must not wait")
    }

    func testAServerThatNeverAnswersTimesOutWithinTheConnectLimit() throws {
        // Whole seconds: swift-corelibs URLSession (Linux) rounds a fractional
        // timeout down, macOS does not.
        let gx = try client(limits: ServerTimeLimits(connect: 1, quickRequest: 5, pollInterval: 0.05)) { _ in .hang }
        let calls: [() throws -> Void] = [{ _ = try gx.health() },
                                          { _ = try gx.transcribe(audioFile: try self.recording(), budget: 60) }]
        for call in calls {
            let started = Date()
            XCTAssertEqual(error(call), .timeout)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertGreaterThanOrEqual(elapsed, 0.8, "the silence limit is what ended the wait")
            XCTAssertLessThan(elapsed, 3)
        }
    }

    func testTheStandardConnectLimitIsAboutTwoSeconds() {
        XCTAssertEqual(ServerTimeLimits.standard.connect, 2)
        XCTAssertLessThanOrEqual(ServerTimeLimits.standard.quickRequest, 5)
    }

    func testASlowJobStopsWaitingWhenTheBudgetRunsOut() throws {
        let gx = try client { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-8", "state": "queued"])
                : self.job("job-8", "running")
        }
        let started = Date()
        XCTAssertEqual(error { _ = try gx.transcribe(audioFile: try recording(), budget: 0.6) }, .timeout)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.5)
        XCTAssertLessThan(elapsed, 2, "the budget is a hard limit")
    }

    func testCancellingStopsWaitingForTheJob() throws {
        let gx = try client { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-9", "state": "queued"])
                : self.job("job-9", "running")
        }
        let cancelAt = Date().addingTimeInterval(0.3)
        let started = Date()
        XCTAssertEqual(error {
            _ = try gx.transcribe(audioFile: try recording(), model: nil, language: nil, budget: 30,
                                  isCancelled: { Date() >= cancelAt })
        }, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAConnectionClosedWithoutAnAnswerFailsAtOnce() throws {
        // The server closes remote connections without an answer while it has
        // no usable key. URLSession reports that as a lost connection or a bad
        // server response depending on the platform; either way it is fast.
        let gx = try client { _ in .close }
        let started = Date()
        let failure = error { _ = try gx.health() }
        XCTAssertTrue(failure == .unreachable || failure?.reason == "bad_response", "\(String(describing: failure))")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAMissingRecordingFailsBeforeAnyRequest() throws {
        let gx = try client { _ in FakeSpeechServer.json(202, ["id": "x", "state": "queued"]) }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("gx-missing-\(UUID().uuidString).wav")
        XCTAssertEqual(error { _ = try gx.transcribe(audioFile: missing, budget: 5) }, .unreadableAudio)
        XCTAssertEqual(server?.requests.count, 0)
    }

    // MARK: Configuration and the key

    func testConfiguredNeedsAUsableAddressAndThatServersOwnKey() throws {
        let keys = MemoryServerKeyStore(keys: ["a": key])
        var server = SpeechServer(id: "a", name: "Studio", host: "100.64.0.7", port: 8788)
        let gx = try SpeechServerClient.configured(server: server, keyStore: keys)
        XCTAssertEqual(gx.endpoint.baseURL.absoluteString, "http://100.64.0.7:8788")

        server.host = ""
        XCTAssertEqual(error { _ = try SpeechServerClient.configured(server: server, keyStore: keys) }, .notConfigured)
        server.host = "100.64.0.7"
        let other = SpeechServer(id: "b", host: "100.64.0.7")
        XCTAssertEqual(error { _ = try SpeechServerClient.configured(server: other, keyStore: keys) }, .notConfigured,
                       "a server never borrows another server's key")
        let broken = MemoryServerKeyStore(keys: ["a": key])
        broken.failure = .keychain(status: -25308)
        XCTAssertEqual(error { _ = try SpeechServerClient.configured(server: server, keyStore: broken) }, .notConfigured)
    }

    /// Issue #80: `/health` may carry the server's own name.
    func testHealthReadsTheServersOwnNameWhenThereIsOne() throws {
        let named = try client { _ in FakeSpeechServer.json(200, ["status": "ok", "whisper": true, "name": "studio"]) }
        XCTAssertEqual(try named.health().name, "studio")
        server?.stop()
        let unnamed = try client { _ in FakeSpeechServer.json(200, ["status": "ok", "whisper": true, "name": 7]) }
        XCTAssertNil(try unnamed.health().name)
    }

    /// Connect's stt check: an empty `POST /stt`, never audio. Only the two
    /// answers the server gives an accepted empty body pass (issue #80).
    func testTheTranscriptionAccessCheckSendsNoAudioAndAcceptsOnlyTheDocumentedAnswers() throws {
        let accepted: [FakeSpeechServer.Answer] = [FakeSpeechServer.json(400, ["error": "empty body"]),
                                                   FakeSpeechServer.json(503, ["error": "whisper disabled"])]
        for answer in accepted {
            let gx = try client { _ in answer }
            XCTAssertNoThrow(try gx.checkTranscriptionAccess())
            let request = try XCTUnwrap(server?.requests.first)
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/stt")
            XCTAssertEqual(request.body, Data())
            XCTAssertEqual(request.headers["authorization"], "Bearer \(key)")
            server?.stop()
        }
        let refused: [(FakeSpeechServer.Answer, SpeechServerError)] = [
            (FakeSpeechServer.json(403, ["error": "forbidden", "reason": "missing_scope"]), .forbidden(reason: "missing_scope")),
            (FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "expired_key"]), .unauthorized(reason: "expired_key")),
        ]
        for (answer, expected) in refused {
            let gx = try client { _ in answer }
            XCTAssertEqual(error { try gx.checkTranscriptionAccess() }, expected)
            server?.stop()
        }
        let odd = try client { _ in FakeSpeechServer.json(200, ["text": ""]) }
        XCTAssertNotNil(error { try odd.checkTranscriptionAccess() }, "a 200 to an empty body is not a documented answer")
    }

    func testTheKeyNeverAppearsInDescriptionsOrErrors() throws {
        let gx = try client { _ in FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "invalid_key"]) }
        var dumped = ""
        dump(gx, to: &dumped)
        let texts = [String(describing: gx), String(reflecting: gx), "\(gx)", dumped]
        for text in texts {
            XCTAssertFalse(text.contains(key), text)
            XCTAssertFalse(text.contains("fakeSecret"), text)
        }
        let failure = try XCTUnwrap(error { _ = try gx.health() })
        XCTAssertFalse(String(describing: failure).contains(key))
        XCTAssertFalse(failure.localizedDescription.contains(key))
    }

    func testFailureReasonsAreStableNames() {
        let all: [SpeechServerError] = [.notConfigured, .unreachable, .timeout, .unauthorized(reason: "x"),
                                    .forbidden(reason: nil), .unavailable(message: nil),
                                    .serverError(status: 400, message: nil), .jobFailed(message: nil),
                                    .badResponse(detail: "x"), .unreadableAudio, .cancelled, .blockedOnThisMac]
        XCTAssertEqual(all.map(\.reason),
                       ["not_configured", "unreachable", "timeout", "unauthorized", "forbidden", "unavailable",
                        "server_error", "job_failed", "bad_response", "unreadable_audio", "cancelled",
                        "blocked_on_this_mac"])
        XCTAssertEqual(SpeechServerError.blockedOnThisMac.description,
                       "blocked_on_this_mac (plain HTTP refused by App Transport Security, NSURLError -1022)")
        XCTAssertEqual(SpeechServerError.unauthorized(reason: "expired_key").description, "unauthorized (expired_key)")
        XCTAssertEqual(SpeechServerError.unauthorized(reason: "synthetic secret").description, "unauthorized",
                       "a reason outside the documented codes is never printed")
        XCTAssertEqual(SpeechServerError.serverError(status: 400, message: "unknown voice").description,
                       "server_error (HTTP 400)")
    }

    func testTransportFailuresMapToTypedErrors() {
        func url(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }
        XCTAssertEqual(SpeechServerClient.transportError(url(NSURLErrorTimedOut)), .timeout)
        XCTAssertEqual(SpeechServerClient.transportError(url(NSURLErrorCancelled)), .cancelled)
        for code in [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                     NSURLErrorCannotFindHost] {
            XCTAssertEqual(SpeechServerClient.transportError(url(code)), .unreachable, "\(code)")
        }
        XCTAssertEqual(SpeechServerClient.transportError(url(NSURLErrorBadServerResponse)).reason, "bad_response")
        // An ATS refusal is a problem with this Mac's build (issue #74): it
        // must look neither like a dead server nor like a server answering badly.
        XCTAssertEqual(SpeechServerClient.transportError(url(-1022)), .blockedOnThisMac)
        XCTAssertEqual(SpeechServerClient.transportError(NSError(domain: "other", code: 1)), .unreachable)
    }

    // MARK: App Transport Security (issue #74)

    /// The package root (`VoiceHub/`), through any symlinks to this file.
    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func atsDictionary(_ plist: String) throws -> [String: Any] {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(plist))
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any], "\(plist) has no ATS dictionary")
    }

    /// The signed app (`Info-Voice.plist`, used by build.sh) and the Xcode
    /// target allow plain HTTP with `NSAllowsArbitraryLoads` alone. Any of
    /// the keys below makes macOS ignore it: with `NSAllowsLocalNetworking`
    /// next to it the server at 100.x still failed with -1022 (probed on the Mac).
    func testTheAppAllowsArbitraryLoadsWithNothingThatCancelsIt() throws {
        for plist in ["Info-Voice.plist", "Xcode/VoiceHub-Info.plist"] {
            let ats = try atsDictionary(plist)
            XCTAssertEqual(ats["NSAllowsArbitraryLoads"] as? Bool, true, plist)
            for cancelling in ATSRule.keysThatCancelArbitraryLoads {
                XCTAssertNil(ats[cancelling], "\(plist): \(cancelling) switches NSAllowsArbitraryLoads off")
            }
            XCTAssertNil(ats["NSExceptionDomains"], "\(plist): server addresses are typed by the user, not a fixed domain")
        }
    }

    /// The server URL built from a user-entered address (Tailscale 100.64/10,
    /// LAN, IPv6, loopback) is plain HTTP to a numeric host, and the shipped
    /// ATS dictionary allows it under the rule below.
    func testThePlistAllowsPlainHTTPToTheServerAtANumericAddress() throws {
        let ats = try atsDictionary("Info-Voice.plist")
        for typed in ["100.64.0.7", "100.127.255.254", "198.51.100.7", "[2001:DB8::7]", "127.0.0.1", "::1"] {
            let endpoint = try XCTUnwrap(ServerEndpoint(host: typed, port: SpeechServer.defaultPort), typed)
            let url = endpoint.baseURL.appendingPathComponent("health")
            XCTAssertEqual(url.scheme, "http", typed)
            let host = try XCTUnwrap(url.host, typed)
            XCTAssertEqual(ATSRule.allowsPlainHTTP(to: host, ats: ats), true, "\(typed) -> \(url)")
        }
    }

    /// The rule itself, against what the probe app proved on the Mac (#74).
    func testTheATSRuleMatchesTheProbeResults() {
        let tailscale = "100.64.0.7"
        // 1.6.56's dictionary: loopback works, Tailscale's 100.x is -1022.
        let localOnly: [String: Any] = ["NSAllowsLocalNetworking": true]
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: "127.0.0.1", ats: localOnly), true)
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: tailscale, ats: localOnly), false)
        // Both keys: LocalNetworking wins, still -1022.
        let both: [String: Any] = ["NSAllowsArbitraryLoads": true, "NSAllowsLocalNetworking": true]
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: tailscale, ats: both), false)
        // ArbitraryLoads alone: the server and loopback both answer.
        let arbitrary: [String: Any] = ["NSAllowsArbitraryLoads": true]
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: tailscale, ats: arbitrary), true)
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: "127.0.0.1", ats: arbitrary), true)
        // No dictionary: plain HTTP is refused.
        XCTAssertEqual(ATSRule.allowsPlainHTTP(to: tailscale, ats: [:]), false)
    }

    /// With ATS relaxed for every host, nothing else may rely on it: the only
    /// plain-HTTP URLs in the sources are the speech servers's and the voice-hub
    /// command's, both built from a validated numeric address.
    func testThePlainHTTPURLsInTheSourcesAreOnlyTheNumericServerAndCLIAddresses() throws {
        let sources = packageRoot.appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), code.contains("\"http://") else { continue }
                found.append("\(file.lastPathComponent):\(number + 1)")
            }
        }
        XCTAssertEqual(Set(found.map { String($0.split(separator: ":")[0]) }), ["SpeechServerSettings.swift", "VoiceHubCLI.swift"],
                       "\(found)")
        XCTAssertEqual(found.count, 2, "\(found)")
    }

    // MARK: Redirects, audio validation, diagnostics (review pass 1)

    private func scratchAudioFile() throws -> URL { try recording(Data("synthetic audio bytes".utf8)) }

    /// 301/302/307/308 to another origin: that origin receives nothing, and
    /// the 3xx is a typed `bad_response`.
    func testRedirectsToAnotherOriginAreRefusedAndSendNothing() throws {
        for status in [301, 302, 307, 308] {
            let destination = try FakeSpeechServer { _ in FakeSpeechServer.json(200, ["text": "redirected", "id": "x"]) }
            defer { destination.stop() }
            let gx = try client { _ in
                .reply(status: status, contentType: "text/plain\r\nLocation: http://127.0.0.1:\(destination.port)/stt", body: Data())
            }
            let upload = error { _ = try gx.transcribe(audioFile: try scratchAudioFile(), budget: 3) }
            XCTAssertEqual(upload?.reason, "bad_response", "stt \(status): \(String(describing: upload))")
            let tts = error { _ = try gx.synthesize(ServerSpeechRequest(text: "synthetic private text"), budget: 3) }
            XCTAssertEqual(tts?.reason, "bad_response", "tts \(status)")
            XCTAssertEqual(error { _ = try gx.health() }?.reason, "bad_response", "health \(status)")
            // Give a (wrongly) followed redirect time to arrive.
            Thread.sleep(forTimeInterval: 0.2)
            XCTAssertEqual(destination.requests.count, 0, "\(status): the redirect target must get no request at all")
            XCTAssertTrue(destination.requests.compactMap { $0.headers["authorization"] }.isEmpty)
            XCTAssertTrue(destination.requests.allSatisfy { $0.body.isEmpty })
            server?.stop()
        }
    }

    func testRedirectToTheSameOriginIsRefusedToo() throws {
        let gx = try client { request in
            request.path == "/health"
                ? .reply(status: 307, contentType: "text/plain\r\nLocation: /elsewhere", body: Data())
                : FakeSpeechServer.json(200, ["status": "ok"])
        }
        XCTAssertEqual(error { _ = try gx.health() }?.reason, "bad_response")
        XCTAssertEqual(server?.requests.map(\.path), ["/health"])
    }

    func testResultsThatAreNotSupportedAudioAreBadResponses() throws {
        // Real files, so each case fails on its type or format, not its content.
        let wav = ServerAudioFixtures.pcmWAV
        let ogg = ServerAudioFixtures.opusOgg
        let html = Data("<html>proxy error</html>".utf8)
        let bad: [(String?, Data, String?)] = [
            ("text/html", html, nil), ("text/plain", Data("hello".utf8), nil),
            ("audio/wav", html, nil),                    // right type, wrong content
            ("audio/wav", Data("RIFF".utf8), nil),       // truncated
            ("audio/ogg", wav, nil), ("audio/wav", ogg, nil), ("application/octet-stream", wav, nil),
            (nil, wav, nil), ("audio/wav", Data(), nil),
            ("audio/wav", wav, "ogg"), ("audio/ogg", ogg, "wav"),   // not the requested format
        ]
        for (type, body, format) in bad {
            // Direct answer.
            var gx = try client { _ in .reply(status: 200, contentType: type, body: body) }
            XCTAssertEqual(error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: format), budget: 3) }?.reason,
                           "bad_response", "direct \(String(describing: type)) \(format ?? "-")")
            server?.stop()
            // Async job result.
            gx = try client { request in
                switch request.path {
                case "/tts": return FakeSpeechServer.json(202, ["id": "job-9", "state": "queued"])
                case "/jobs/job-9": return self.job("job-9", "done")
                default: return .reply(status: 200, contentType: type, body: body)
                }
            }
            XCTAssertEqual(error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: format), budget: 3) }?.reason,
                           "bad_response", "job \(String(describing: type)) \(format ?? "-")")
            server?.stop()
        }
    }

    func testValidWAVOggAndOpusAreAccepted() throws {
        let wav = ServerAudioFixtures.pcmWAV
        let float = ServerAudioFixtures.floatWAV
        let ogg = ServerAudioFixtures.opusOgg
        let good: [(String, Data, String?)] = [
            ("audio/wav", wav, nil), ("audio/wav", wav, "wav"), ("audio/x-wav", wav, "WAV"),
            ("audio/wav; charset=binary", wav, nil), ("audio/wav", float, "wav"),
            ("audio/ogg", ogg, "ogg"), ("audio/ogg", ogg, "opus"), ("audio/opus", ogg, "opus"),
            ("application/ogg", ogg, nil),
        ]
        for (type, body, format) in good {
            for async in [false, true] {
                let gx = try client(answering: type, body, async: async)
                let speech = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: format), budget: 3)
                XCTAssertEqual(speech.audio, body, "\(type) async=\(async)")
                XCTAssertEqual(speech.jobID, async ? "job-7" : nil)
                server?.stop()
            }
        }
    }

    /// Issue #57: a signature, a header without its samples or a cut-off file
    /// is not speech, on the direct answer and on the job result alike.
    func testSignatureOnlyAndCutOffAudioAreBadResponsesOnBothPaths() throws {
        let wav = ServerAudioFixtures.pcmWAV
        let ogg = ServerAudioFixtures.opusOgg
        let header = ServerAudioFixtures.riff([("fmt ", ServerAudioFixtures.fmt())], riffSize: 36 + 4800)
            + Data("data".utf8) + ServerAudioFixtures.le32(4800)
        let bad: [(String, String, Data, String)] = [
            ("RIFF/WAVE signature only", "audio/wav", Data("RIFF\0\0\0\0WAVE".utf8), "wav"),
            ("WAV header declaring 4,800 missing sample bytes", "audio/wav", header, "wav"),
            ("WAV cut in half", "audio/wav", wav.prefix(wav.count / 2), "wav"),
            ("WAV one byte short", "audio/wav", wav.dropLast(), "wav"),
            ("OggS signature only", "audio/ogg", Data("OggS".utf8), "opus"),
            ("Ogg page header without lacing or payload", "audio/ogg", ogg.prefix(27), "opus"),
            ("Ogg cut in half", "audio/ogg", ogg.prefix(ogg.count / 2), "opus"),
            ("Ogg one byte short", "audio/ogg", ogg.dropLast(), "ogg"),
        ]
        for (label, type, body, format) in bad {
            for async in [false, true] {
                for requested in [format, nil] {
                    let gx = try client(answering: type, body, async: async)
                    let failure = error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: requested), budget: 3) }
                    XCTAssertEqual(failure?.reason, "bad_response", "\(label) async=\(async) format=\(requested ?? "-")")
                    server?.stop()
                }
            }
        }
    }

    /// Review pass 1: unplayable audio whose container lengths are all
    /// consistent (retagged extensible WAV, Opus head without its channel map,
    /// OpusTags with a vendor length past the packet) is `bad_response` on the
    /// direct answer and on the job result; the real files next to them pass.
    func testMalformedCodecHeadersAreBadResponsesOnBothPaths() throws {
        typealias F = ServerAudioFixtures
        var retagged = F.pcmWAV
        retagged.replaceSubrange(20..<22, with: [0xFE, 0xFF])
        let bad: [(String, String, Data, String)] = [
            ("PCM WAV retagged 0xFFFE with a 16-byte fmt", "audio/wav", retagged, "wav"),
            ("Opus head changed to mapping family 1", "audio/ogg",
             F.patchingOpusPacket(F.opusOgg, page: 0, at: 18, with: [1]), "opus"),
            ("OpusTags vendor length 0x7fffffff", "audio/ogg",
             F.patchingOpusPacket(F.opusOgg, page: 1, at: 8, with: [0xFF, 0xFF, 0xFF, 0x7F]), "opus"),
        ]
        for (label, type, body, format) in bad {
            for async in [false, true] {
                let gx = try client(answering: type, body, async: async)
                let failure = error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: format), budget: 3) }
                XCTAssertEqual(failure?.reason, "bad_response", "\(label) async=\(async)")
                server?.stop()
            }
        }
        // Controls: the genuine PCM, extensible-float and libopus files.
        for (type, body, format) in [("audio/wav", F.pcmWAV, "wav"), ("audio/wav", F.floatWAV, "wav"),
                                     ("audio/ogg", F.opusOgg, "opus")] {
            for async in [false, true] {
                let gx = try client(answering: type, body, async: async)
                XCTAssertEqual(try gx.synthesize(ServerSpeechRequest(text: "Hi", format: format), budget: 3).audio, body)
                server?.stop()
            }
        }
    }

    /// Issue #63 (PR #61 review pass 2): the real libopus file with a
    /// length-correct but unsupported OpusHead is `bad_response` on the direct
    /// answer and on the job result; legal mono family 1 and 255 heads on the
    /// same audio still come through.
    func testUnsupportedOpusMappingFamiliesAreBadResponsesOnBothPaths() throws {
        typealias F = ServerAudioFixtures
        func head(channels: UInt8, family: UInt8) -> Data {
            F.mappedHead(channels: channels, family: family, streams: channels, coupled: 0, map: Array(0..<channels))
        }
        let bad: [(String, Data)] = [
            ("family 1 with nine channels", F.replacingOpusHead(head(channels: 9, family: 1))),
            ("family 254 mono", F.replacingOpusHead(head(channels: 1, family: 254))),
            ("family 2 mono", F.replacingOpusHead(head(channels: 1, family: 2))),
        ]
        for (label, body) in bad {
            for async in [false, true] {
                for type in ["audio/ogg", "audio/opus"] {
                    let gx = try client(answering: type, body, async: async)
                    let failure = error { _ = try gx.synthesize(ServerSpeechRequest(text: "Hi", format: "opus"), budget: 3) }
                    XCTAssertEqual(failure?.reason, "bad_response", "\(label) \(type) async=\(async)")
                    server?.stop()
                }
            }
        }
        let good: [(String, Data)] = [
            ("family 0 (genuine)", F.opusOgg),
            ("family 1 mono", F.replacingOpusHead(head(channels: 1, family: 1))),
            ("family 255 mono", F.replacingOpusHead(head(channels: 1, family: 255))),
        ]
        for (label, body) in good {
            for async in [false, true] {
                let gx = try client(answering: "audio/ogg", body, async: async)
                XCTAssertEqual(try gx.synthesize(ServerSpeechRequest(text: "Hi", format: "opus"), budget: 3).audio, body,
                               "\(label) async=\(async)")
                server?.stop()
            }
        }
    }

    /// A server that answers TTS with `body`, directly or as a finished job's result.
    private func client(answering type: String, _ body: Data, async: Bool) throws -> SpeechServerClient {
        try client { request in
            switch (async, request.path) {
            case (true, "/tts"): return FakeSpeechServer.json(202, ["id": "job-7", "state": "queued"])
            case (true, "/jobs/job-7"): return self.job("job-7", "done")
            case (true, "/jobs/job-7/result"), (false, "/tts"): return .reply(status: 200, contentType: type, body: body)
            default: return FakeSpeechServer.json(404, ["error": "not found"])
            }
        }
    }

    /// A server that echoes the key and the submitted text in its errors:
    /// none of it may reach a diagnostic string, reflection or dump.
    func testEchoedKeyAndTextNeverReachErrorDiagnostics() throws {
        let text = "synthetic private text"
        let echo = "rejected \(text) Authorization Bearer \(key) /private/path"
        let answers: [FakeSpeechServer.Answer] = [
            FakeSpeechServer.json(401, ["error": echo, "reason": echo]),
            FakeSpeechServer.json(403, ["error": echo, "reason": echo]),
            FakeSpeechServer.json(503, ["error": echo]),
            FakeSpeechServer.json(400, ["error": echo]),
            FakeSpeechServer.json(500, ["error": echo, "reason": echo]),
        ]
        var failures: [SpeechServerError] = []
        for answer in answers {
            let gx = try client { _ in answer }
            failures.append(try XCTUnwrap(error { _ = try gx.synthesize(ServerSpeechRequest(text: text), budget: 3) }))
            server?.stop()
        }
        // A failed job whose error echoes everything.
        let gx = try client { request in
            request.path == "/tts" ? FakeSpeechServer.json(202, ["id": "job-8", "state": "queued"])
                : self.job("job-8", "failed", extra: ["error": echo])
        }
        let failed = try XCTUnwrap(error { _ = try gx.synthesize(ServerSpeechRequest(text: text), budget: 3) })
        XCTAssertEqual(failed, .jobFailed(message: nil))
        failures.append(failed)
        XCTAssertEqual(failures.map(\.reason),
                       ["unauthorized", "forbidden", "unavailable", "server_error", "server_error", "job_failed"])
        for failure in failures {
            var dumped = ""
            dump(failure, to: &dumped)
            let texts = [String(describing: failure), String(reflecting: failure), "\(failure)", dumped,
                         failure.localizedDescription, failure.description]
            for output in texts {
                for secret in [key, "fakeSecret", text, "Bearer", "/private/path", "rejected"] {
                    XCTAssertFalse(output.contains(secret), "\(secret) leaked in \(output)")
                }
            }
        }
    }
}

/// A thread-safe counter for fake-server handlers.
final class ServerPollCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    /// The current value, then adds one.
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        defer { value += 1 }
        return value
    }
}


/// What macOS ATS does with plain HTTP to a numeric host, as far as it is
/// documented and was proven by the #74 probe (macOS 14+). Test-only: it
/// keeps the plist from drifting back to a dictionary the probe showed fails.
/// `nil` means "not proven either way"; the tests never accept a `nil`.
enum ATSRule {
    /// Apple: if any of these is present, `NSAllowsArbitraryLoads` is ignored.
    static let keysThatCancelArbitraryLoads = ["NSAllowsLocalNetworking", "NSAllowsArbitraryLoadsInWebContent",
                                               "NSAllowsArbitraryLoadsForMedia"]

    static func allowsPlainHTTP(to host: String, ats: [String: Any]) -> Bool? {
        let cancelled = keysThatCancelArbitraryLoads.contains { ats[$0] != nil }
        if ats["NSAllowsArbitraryLoads"] as? Bool == true, !cancelled { return true }
        let loopback = host == "::1" || host == "[::1]" || host.hasPrefix("127.")
        if ats["NSAllowsLocalNetworking"] as? Bool == true {
            // Probe: 127.0.0.1 answered, Tailscale's 100.64/10 was -1022.
            if loopback { return true }
            if isTailscale(host) { return false }
            return nil
        }
        return false
    }

    private static func isTailscale(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}

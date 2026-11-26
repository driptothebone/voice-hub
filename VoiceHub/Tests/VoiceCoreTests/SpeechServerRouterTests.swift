import XCTest
@testable import VoiceCore

/// Routing to the speech servers in order, with automatic fallback to this Mac
/// (issues #52, #80), end to
/// end through the real `SpeechServerClient` and a fake server on loopback.
final class SpeechServerRouterTests: XCTestCase {
    private let key = "vhk_test0001_fakeSecretForTestsOnly0123456789"
    private let fast = ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05)
    /// Tiny files get the base budget; tests keep it short.
    private let quick = ServerRoutingBudget(sttBase: 1, sttPerAudioSecond: 0, ttsBase: 1, ttsPerCharacter: 0,
                                        cooldown: 30)
    private var server: FakeSpeechServer?
    private var scratch: [URL] = []

    override func tearDown() {
        server?.stop()
        server = nil
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        super.tearDown()
    }

    // MARK: Fixtures

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gx-router-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(folder)
        return folder
    }

    private func recording() throws -> URL {
        let file = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: file)
        return file
    }

    private func log(now: @escaping () -> Date = Date.init) throws -> ServerFallbackLog {
        ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), now: now, notify: false)
    }

    private func endpoint(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer) throws -> ServerEndpoint {
        let fake = try FakeSpeechServer(handler: handler)
        server = fake
        return try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
    }

    private func router(_ endpoint: ServerEndpoint?, key: String? = nil, selected: Bool = true,
                        log: ServerFallbackLog?, budget: ServerRoutingBudget? = nil,
                        clock: ServerTestClock? = nil, notes: ServerNotes? = nil) -> SpeechServerRouter {
        let secret = key ?? self.key
        let limits = fast
        return SpeechServerRouter(
            isSelected: { selected },
            makeClient: {
                guard let endpoint else { throw SpeechServerError.notConfigured }
                return SpeechServerClient(endpoint: endpoint, key: secret, limits: limits)
            },
            log: log, budget: budget ?? quick, now: clock?.read ?? Date.init,
            diagnostics: { notes?.add($0) })
    }

    private func sttOK(_ text: String = "hello from the server") -> (FakeSpeechServer.Request) -> FakeSpeechServer.Answer {
        { request in
            switch (request.method, request.path) {
            case ("POST", "/stt"): return FakeSpeechServer.json(202, ["id": "job-1", "state": "queued"])
            case ("GET", "/jobs/job-1"): return FakeSpeechServer.json(200, ["id": "job-1", "state": "done", "text": text])
            default: return FakeSpeechServer.json(404, ["error": "not found"])
            }
        }
    }

    // A complete WAV: since #57 the client refuses a header-only body.
    private static let wav = ServerAudioFixtures.pcmWAV

    private func ttsOK() -> (FakeSpeechServer.Request) -> FakeSpeechServer.Answer {
        { request in
            switch (request.method, request.path) {
            case ("POST", "/tts"): return FakeSpeechServer.json(202, ["id": "job-2", "state": "queued"])
            case ("GET", "/jobs/job-2"): return FakeSpeechServer.json(200, ["id": "job-2", "state": "done"])
            case ("GET", "/jobs/job-2/result"): return .reply(status: 200, contentType: "audio/wav", body: Self.wav)
            default: return FakeSpeechServer.json(404, ["error": "not found"])
            }
        }
    }

    private func fallback<Value>(_ attempt: ServerAttempt<Value>, file: StaticString = #filePath,
                                 line: UInt = #line) -> ServerFallbackEvent? {
        guard case .useThisMac(let event) = attempt else {
            XCTFail("expected a fallback to this Mac, got \(attempt)", file: file, line: line)
            return nil
        }
        XCTAssertNotNil(event, "a request meant for a server must be counted", file: file, line: line)
        return event
    }

    // MARK: server ok

    func testServerOkTranscribesOnTheServerAndCountsNoFallback() throws {
        let counts = try log()
        let gx = router(try endpoint(sttOK()), log: counts)
        let audio = try recording()
        let attempt = gx.transcribe(audioFile: audio, model: "large-v3", language: "en",
                                    source: .dictation, localAvailable: true)
        guard case .done(let transcript) = attempt else { return XCTFail("expected the server result, got \(attempt)") }
        XCTAssertEqual(transcript.text, "hello from the server")
        XCTAssertEqual(server?.requests.first?.query["model"], "large-v3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "the recording stays on this Mac")

        let snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.routed, 1)
        XCTAssertEqual(snapshot.doneOnServer, 1)
        XCTAssertEqual(snapshot.fallbacks, 0)
        XCTAssertEqual(snapshot.fallbackRate, 0)
    }

    func testServerOkReadsAloudOnTheServer() throws {
        let counts = try log()
        let gx = router(try endpoint(ttsOK()), log: counts)
        let attempt = gx.synthesize(ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: "River", format: "wav"),
                                    source: .readAloud, localAvailable: true)
        guard case .done(let speech) = attempt else { return XCTFail("expected the server audio, got \(attempt)") }
        XCTAssertEqual(speech.audio, Self.wav)
        XCTAssertEqual(counts.snapshot().doneOnServer, 1)
    }

    func testNotSelectedNeverTouchesTheServerAndCountsNothing() throws {
        let counts = try log()
        let gx = router(try endpoint(sttOK()), selected: false, log: counts)
        let attempt = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                    source: .api, localAvailable: true)
        guard case .useThisMac(let event) = attempt else { return XCTFail("expected this Mac, got \(attempt)") }
        XCTAssertNil(event, "using this Mac by choice is not a fallback")
        XCTAssertEqual(server?.requests.count, 0)
        XCTAssertEqual(counts.snapshot().routed, 0)
        XCTAssertFalse(gx.routesToServer)
    }

    // MARK: server down

    func testServerDownFallsBackAtOnceAndIsCounted() throws {
        let counts = try log()
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let notes = ServerNotes()
        let gx = router(dead, log: counts, notes: notes)
        let started = Date()
        let event = fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                           source: .api, localAvailable: true))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "a dead server must not hold up the request")
        XCTAssertEqual(event?.reason, "unreachable")
        XCTAssertEqual(event?.direction, .serverToThisMac)
        XCTAssertEqual(event?.kind, .stt)
        XCTAssertEqual(event?.source, .api)
        XCTAssertEqual(event?.serverTried, true)

        let snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.routed, 1)
        XCTAssertEqual(snapshot.fallbacks, 1)
        XCTAssertEqual(snapshot.fallbacksByReason, ["unreachable": 1])
        XCTAssertEqual(snapshot.lastFallback, event)
        XCTAssertEqual(snapshot.fallbackRate, 1)
        XCTAssertEqual(notes.lines.count, 2, "the server's failure, then the fallback")
        XCTAssertTrue(notes.lines[0].hasPrefix("Speech server Test server: stt api failed (unreachable)"), notes.lines[0])
        XCTAssertTrue(notes.lines[1].contains("done on this Mac instead (unreachable)"), notes.lines[1])
    }

    func testAServerThatNeverAnswersFallsBackWithinTheConnectLimit() throws {
        let counts = try log()
        let gx = router(try endpoint { _ in .hang }, log: counts,
                        budget: ServerRoutingBudget(ttsBase: 30, ttsPerCharacter: 0, cooldown: 30))
        let started = Date()
        let event = fallback(gx.synthesize(ServerSpeechRequest(text: "Hello"), source: .api, localAvailable: true))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(event?.reason, "timeout")
        XCTAssertLessThan(elapsed, 3, "silence is bounded by the connect limit, not the 30 s job budget")
    }

    func testAfterTheServerWasDownItIsSkippedForTheCooldownThenTriedAgain() throws {
        let clock = ServerTestClock()
        let counts = try log(now: clock.read)
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let gx = router(dead, log: counts, clock: clock)
        XCTAssertEqual(fallback(gx.synthesize(ServerSpeechRequest(text: "one"), source: .api, localAvailable: true))?.serverTried,
                       true)

        clock.advance(10)
        let started = Date()
        let skipped = fallback(gx.synthesize(ServerSpeechRequest(text: "two"), source: .api, localAvailable: true))
        XCTAssertEqual(skipped?.serverTried, false, "within the cool-down the server is not tried")
        XCTAssertEqual(skipped?.reason, "unreachable", "the skip keeps the reason the server was down")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)

        clock.advance(25)
        let retried = fallback(gx.synthesize(ServerSpeechRequest(text: "three"), source: .api, localAvailable: true))
        XCTAssertEqual(retried?.serverTried, true, "after the cool-down the server is tried again")
        XCTAssertEqual(counts.snapshot().fallbacks, 3, "every request done locally is counted, skipped ones too")
    }

    func testTheServerIsUsedAgainAsSoonAsItIsBackAfterTheCooldown() throws {
        let clock = ServerTestClock()
        let counts = try log(now: clock.read)
        let up = ServerFlag()
        let ok = sttOK()
        let gx = router(try endpoint { up.value ? ok($0) : .close }, log: counts, clock: clock)
        _ = fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                   source: .dictation, localAvailable: true))
        up.value = true
        clock.advance(31)
        guard case .done = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                         source: .dictation, localAvailable: true) else {
            return XCTFail("the server is back and must be used")
        }
        XCTAssertEqual(counts.snapshot().routed, 2)
        XCTAssertEqual(counts.snapshot().doneOnServer, 1)
    }

    // MARK: server slow

    func testASlowServerJobIsAbandonedAtTheBudgetAndDoneLocally() throws {
        let counts = try log()
        let gx = router(try endpoint { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-7", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-7", "state": "running"])
        }, log: counts)
        let started = Date()
        let event = fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                           source: .dictation, localAvailable: true))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(event?.reason, "timeout")
        XCTAssertGreaterThanOrEqual(elapsed, 0.8, "the budget (1 s here) is what ended it")
        XCTAssertLessThan(elapsed, 3)
    }

    func testBudgetsGrowWithTheWorkAndStayBounded() {
        let budget = ServerRoutingBudget.standard
        XCTAssertEqual(budget.transcription(audioBytes: 0), 15)
        // 60 s of 16 kHz mono 16-bit audio: 15 s + 30 s.
        XCTAssertEqual(budget.transcription(audioBytes: 44 + 60 * 32_000), 45, accuracy: 0.001)
        XCTAssertEqual(budget.transcription(audioBytes: 44 + 3600 * 32_000), 600, "never past the Mac's own deadline")
        XCTAssertEqual(budget.synthesis(characters: 0), 15)
        XCTAssertEqual(budget.synthesis(characters: 1000), 35, accuracy: 0.001)
        XCTAssertEqual(budget.synthesis(characters: 12_000), 255, accuracy: 0.001)
        XCTAssertLessThanOrEqual(budget.synthesis(characters: 1_000_000), 300)
        XCTAssertEqual(budget.cooldown, 30)
    }

    // MARK: Bad key and other errors

    func testABadKeyFallsBackAndIsCountedAsUnauthorized() throws {
        let counts = try log()
        let gx = router(try endpoint { _ in FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "invalid_key"]) },
                        key: "vhk_wrong_key", log: counts)
        let event = fallback(gx.synthesize(ServerSpeechRequest(text: "Hello"), source: .readAloud, localAvailable: true))
        XCTAssertEqual(event?.reason, "unauthorized")
        XCTAssertEqual(event?.serverTried, true)

        // A refusal is a fast answer, not a dead server: the next request asks again.
        let next = fallback(gx.synthesize(ServerSpeechRequest(text: "Again"), source: .readAloud, localAvailable: true))
        XCTAssertEqual(next?.serverTried, true)
        XCTAssertEqual(server?.requests.count, 2)
        XCTAssertEqual(counts.snapshot().fallbacksByReason, ["unauthorized": 2])
    }

    func testMissingScopeAndServerErrorsFallBackWithTheirReason() throws {
        let counts = try log()
        let gx = router(try endpoint { request in
            request.path == "/stt"
                ? FakeSpeechServer.json(403, ["error": "forbidden", "reason": "missing_scope"])
                : FakeSpeechServer.json(500, ["error": "boom"])
        }, log: counts)
        XCTAssertEqual(fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                              source: .api, localAvailable: true))?.reason, "forbidden")
        XCTAssertEqual(fallback(gx.synthesize(ServerSpeechRequest(text: "Hi"), source: .api, localAvailable: true))?.reason,
                       "server_error")
    }

    func testAFailedServerJobFallsBack() throws {
        let gx = router(try endpoint { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-5", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-5", "state": "failed", "error": "whisper crashed"])
        }, log: try log())
        XCTAssertEqual(fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                              source: .dictation, localAvailable: true))?.reason, "job_failed")
    }

    func testSelectedButNotConfiguredFallsBackAndIsCounted() throws {
        let counts = try log()
        let gx = router(nil, log: counts)
        let event = fallback(gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                           source: .dictation, localAvailable: true))
        XCTAssertEqual(event?.reason, "not_configured")
        XCTAssertEqual(counts.snapshot().fallbacks, 1)
    }

    // MARK: No local model installed

    func testWithNoLocalModelTheServerStillDoesTheWork() throws {
        let counts = try log()
        let gx = router(try endpoint(sttOK("only the server could do this")), log: counts)
        guard case .done(let transcript) = gx.transcribe(audioFile: try recording(), model: "medium", language: nil,
                                                         source: .api, localAvailable: false) else {
            return XCTFail("the server does not need a model on this Mac")
        }
        XCTAssertEqual(transcript.text, "only the server could do this")
        XCTAssertEqual(counts.snapshot().fallbacks, 0)
    }

    func testWithNoLocalModelAFailedServerIsCountedAsABackupThatWasMissing() throws {
        let counts = try log()
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let notes = ServerNotes()
        let gx = router(dead, log: counts, notes: notes)
        let started = Date()
        let event = fallback(gx.synthesize(ServerSpeechRequest(text: "Hello"), source: .readAloud, localAvailable: false))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(event?.localAvailable, false)
        XCTAssertEqual(counts.snapshot().recent.last?.localAvailable, false)
        XCTAssertTrue(notes.lines.last?.contains("no local model") == true)
    }

    // MARK: Cancel

    func testCancellingIsNeitherAResultNorAFallback() throws {
        let counts = try log()
        let gx = router(try endpoint { request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-6", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-6", "state": "running"])
        }, log: counts, budget: ServerRoutingBudget(sttBase: 30, sttPerAudioSecond: 0, cooldown: 30))
        let cancelAt = Date().addingTimeInterval(0.3)
        let started = Date()
        let attempt = gx.transcribe(audioFile: try recording(), model: nil, language: nil, source: .dictation,
                                    localAvailable: true, isCancelled: { Date() >= cancelAt })
        guard case .cancelled = attempt else { return XCTFail("expected cancelled, got \(attempt)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(counts.snapshot().routed, 0)
        XCTAssertEqual(counts.snapshot().fallbacks, 0)

        let before = server?.requests.count
        guard case .cancelled = gx.transcribe(audioFile: try recording(), model: nil, language: nil, source: .dictation,
                                              localAvailable: true, isCancelled: { true }) else {
            return XCTFail("a request cancelled before it starts sends nothing")
        }
        XCTAssertEqual(server?.requests.count, before)
    }

    // MARK: The counter

    func testTheCounterIsSavedPrivatelyAndReadBack() throws {
        let file = try folder().appendingPathComponent(ServerFallbackLog.fileName)
        let first = ServerFallbackLog(url: file, notify: false)
        first.recordServer(TestServer.reference, kind: .stt)
        let event = ServerFallbackEvent(time: Date(timeIntervalSince1970: 1_794_400_000), direction: .serverToThisMac,
                                    kind: .tts, source: .api, reason: "timeout", serverTried: true, localAvailable: true)
        first.recordFallback(event)

        let again = ServerFallbackLog(url: file, notify: false).snapshot()
        XCTAssertEqual(again, first.snapshot())
        XCTAssertEqual(again.routed, 2)
        XCTAssertEqual(again.fallbackRate, 0.5)
        XCTAssertEqual(again.recent, [event])
        XCTAssertEqual(again.servers[TestServer.id], ServerUseCounts(name: "Test server", done: 1))
        XCTAssertEqual(again.lastServer, TestServer.reference)

        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("\"server_to_this_mac\""))
        XCTAssertTrue(text.contains("\"reason\" : \"timeout\""))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, [ServerFallbackLog.fileName], "no temporary files are left behind")
    }

    func testTheCounterKeepsOnlyRecentEventsButCountsAll() throws {
        let counts = try log()
        for index in 0..<(ServerRoutingCounts.recentLimit + 5) {
            counts.recordFallback(ServerFallbackEvent(time: Date(timeIntervalSince1970: Double(index)), direction: .serverToThisMac,
                                                  kind: .stt, source: .dictation, reason: "unreachable",
                                                  serverTried: true, localAvailable: true))
        }
        let snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.fallbacks, ServerRoutingCounts.recentLimit + 5)
        XCTAssertEqual(snapshot.recent.count, ServerRoutingCounts.recentLimit)
        XCTAssertEqual(snapshot.recent.first?.time, Date(timeIntervalSince1970: 5), "the oldest are dropped first")

        counts.reset()
        XCTAssertEqual(counts.snapshot().routed, 0)
        XCTAssertNil(counts.snapshot().fallbackRate)
    }

    func testADamagedCounterFileStartsAFreshCount() throws {
        let file = try folder().appendingPathComponent(ServerFallbackLog.fileName)
        try Data("{not json".utf8).write(to: file)
        let counts = ServerFallbackLog(url: file, notify: false)
        XCTAssertEqual(counts.snapshot().routed, 0)
        counts.recordServer(TestServer.reference, kind: .tts)
        XCTAssertEqual(ServerFallbackLog(url: file, notify: false).snapshot().doneOnServer, 1)
    }

    func testTheKeyAndTheTextNeverReachTheCounterOrDiagnostics() throws {
        let counts = try log()
        let notes = ServerNotes()
        let gx = router(try endpoint { _ in
            FakeSpeechServer.json(401, ["error": "bad key \(self.key) for 'secret words'", "reason": "invalid_key"])
        }, log: counts, notes: notes)
        _ = gx.synthesize(ServerSpeechRequest(text: "secret words"), source: .api, localAvailable: true)
        let saved = try String(contentsOf: counts.url, encoding: .utf8)
        for text in [saved] + notes.lines {
            XCTAssertFalse(text.contains(key))
            XCTAssertFalse(text.contains("secret words"))
        }
    }

    // MARK: Several servers (issue #80)

    private func server(_ id: String, _ name: String, _ endpoint: ServerEndpoint?) -> SpeechServer {
        SpeechServer(id: id, name: name, host: endpoint?.host ?? "", port: endpoint?.port ?? SpeechServer.defaultPort)
    }

    private func listRouter(_ servers: @escaping () -> [SpeechServer], keys: [String: String] = [:],
                            log: ServerFallbackLog?, clock: ServerTestClock? = nil,
                            notes: ServerNotes? = nil) -> SpeechServerRouter {
        let limits = fast
        let fallbackKey = key
        return SpeechServerRouter(
            isSelected: { true }, servers: servers,
            makeClient: { server in
                guard let endpoint = server.endpoint else { throw SpeechServerError.notConfigured }
                return SpeechServerClient(endpoint: endpoint, key: keys[server.id] ?? fallbackKey, limits: limits)
            },
            log: log, budget: quick, now: clock?.read ?? Date.init, diagnostics: { notes?.add($0) })
    }

    /// A second fake server; `server` holds the first.
    private func secondEndpoint(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer,
                                keep: inout [FakeSpeechServer]) throws -> ServerEndpoint {
        let fake = try FakeSpeechServer(handler: handler)
        keep.append(fake)
        return try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
    }

    func testTheFirstServerInTheListDoesTheWorkAndTheOthersAreNotAsked() throws {
        var fakes: [FakeSpeechServer] = []
        defer { fakes.forEach { $0.stop() } }
        let counts = try log()
        let first = try endpoint(sttOK("from the first"))
        let second = try secondEndpoint(sttOK("from the second"), keep: &fakes)
        let gx = listRouter({ [self.server("a", "Studio Linux", first), self.server("b", "Laptop", second)] }, log: counts)
        guard case .done(let transcript) = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                                         source: .dictation, localAvailable: true) else {
            return XCTFail("expected the first server's transcript")
        }
        XCTAssertEqual(transcript.text, "from the first")
        XCTAssertEqual(transcript.server, SpeechServerRef(id: "a", name: "Studio Linux"), "the value names its server")
        XCTAssertEqual(fakes[0].requests.count, 0, "the next server is not asked")
        let snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.servers["a"], ServerUseCounts(name: "Studio Linux", done: 1))
        XCTAssertNil(snapshot.servers["b"])
        XCTAssertEqual(snapshot.lastServer?.name, "Studio Linux")
    }

    func testADownServerHandsTheRequestToTheNextOneAndOnlyItCoolsDown() throws {
        var fakes: [FakeSpeechServer] = []
        defer { fakes.forEach { $0.stop() } }
        let clock = ServerTestClock()
        let counts = try log(now: clock.read)
        let notes = ServerNotes()
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let second = try endpoint(sttOK("from the laptop"))
        let gx = listRouter({ [self.server("a", "Studio Linux", dead), self.server("b", "Laptop", second)] },
                            log: counts, clock: clock, notes: notes)
        guard case .done(let transcript) = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                                         source: .dictation, localAvailable: true) else {
            return XCTFail("the second server must take over")
        }
        XCTAssertEqual(transcript.server?.name, "Laptop")
        XCTAssertEqual(notes.lines, ["Speech server Studio Linux: stt dictation failed (unreachable); asking the next server"])
        var snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.routed, 1)
        XCTAssertEqual(snapshot.doneOnServer, 1)
        XCTAssertEqual(snapshot.fallbacks, 0, "a server did it: not a fallback")
        XCTAssertEqual(snapshot.servers["a"], ServerUseCounts(name: "Studio Linux", failures: 1,
                                                              failuresByReason: ["unreachable": 1]))
        XCTAssertEqual(snapshot.servers["b"]?.done, 1)
        XCTAssertEqual(gx.state(), .ready, "the second server is still usable")

        // Within the cool-down only the dead server is skipped (no new connect to it).
        clock.advance(5)
        let started = Date()
        guard case .done = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                         source: .dictation, localAvailable: true) else {
            return XCTFail("the second server again")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.servers["a"]?.failures, 1, "a skipped server is not asked, so not counted again")
        XCTAssertEqual(snapshot.servers["b"]?.done, 2)
    }

    func testEveryServerDownIsOneFallbackAndTheStateCoolsDownUntilTheFirstIsBack() throws {
        let clock = ServerTestClock()
        let counts = try log(now: clock.read)
        let deadA = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let deadB = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let gx = listRouter({ [self.server("a", "One", deadA), self.server("b", "Two", deadB)] }, log: counts, clock: clock)
        let event = fallback(gx.synthesize(ServerSpeechRequest(text: "Hi"), source: .readAloud, localAvailable: true))
        XCTAssertEqual(event?.reason, "unreachable")
        XCTAssertEqual(event?.serverTried, true)
        XCTAssertEqual(event?.server?.name, "Two", "the last server asked explains the fallback")
        let snapshot = counts.snapshot()
        XCTAssertEqual(snapshot.routed, 1)
        XCTAssertEqual(snapshot.fallbacks, 1, "one request, one fallback, however many servers failed")
        XCTAssertEqual(snapshot.servers["a"]?.failures, 1)
        XCTAssertEqual(snapshot.servers["b"]?.failures, 1)
        guard case .coolingDown(let reason, let until) = gx.state() else { return XCTFail("every server is skipped") }
        XCTAssertEqual(reason, "unreachable")
        XCTAssertEqual(until, clock.read().addingTimeInterval(30))

        clock.advance(10)
        let skipped = fallback(gx.synthesize(ServerSpeechRequest(text: "Again"), source: .readAloud, localAvailable: true))
        XCTAssertEqual(skipped?.serverTried, false, "nothing was asked during the cool-down")
        XCTAssertEqual(skipped?.server?.name, "One", "the first skipped server explains it")
        clock.advance(21)
        XCTAssertEqual(gx.state(), .ready)
    }

    func testARefusingServerIsNotCooledDownAndTheNextOneIsAsked() throws {
        var fakes: [FakeSpeechServer] = []
        defer { fakes.forEach { $0.stop() } }
        let counts = try log()
        let refusing = try endpoint { _ in FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "revoked_key"]) }
        let second = try secondEndpoint(ttsOK(), keep: &fakes)
        let gx = listRouter({ [self.server("a", "Old", refusing), self.server("b", "New", second)] },
                            keys: ["a": "vhk_old_revoked", "b": key], log: counts)
        for _ in 0..<2 {
            guard case .done(let speech) = gx.synthesize(ServerSpeechRequest(text: "Hi"), source: .api, localAvailable: true) else {
                return XCTFail("the second server reads it")
            }
            XCTAssertEqual(speech.server?.id, "b")
        }
        XCTAssertEqual(server?.requests.count, 2, "a refusal is a fast answer, not a dead server: asked every time")
        XCTAssertEqual(server?.requests.first?.headers["authorization"], "Bearer vhk_old_revoked", "each server gets its own key")
        XCTAssertEqual(fakes[0].requests.first?.headers["authorization"], "Bearer \(key)")
        XCTAssertEqual(counts.snapshot().servers["a"]?.failuresByReason, ["unauthorized": 2])
    }

    func testTheListIsReadForEveryRequestInItsCurrentOrder() throws {
        var fakes: [FakeSpeechServer] = []
        defer { fakes.forEach { $0.stop() } }
        let first = try endpoint(sttOK("A"))
        let second = try secondEndpoint(sttOK("B"), keep: &fakes)
        let order = ServerFlag()
        let gx = listRouter({
            let a = self.server("a", "A", first), b = self.server("b", "B", second)
            return order.value ? [b, a] : [a, b]
        }, log: try log())
        func text() -> String? {
            guard case .done(let transcript) = gx.transcribe(audioFile: try! recording(), model: nil, language: nil,
                                                             source: .api, localAvailable: true) else { return nil }
            return transcript.text
        }
        XCTAssertEqual(text(), "A")
        order.value = true
        XCTAssertEqual(text(), "B", "moving a server up is used at the next request")
    }

    func testServersWithoutAnAddressAreLeftOutAndAnEmptyListIsNotConfigured() throws {
        let counts = try log()
        let ok = try endpoint(sttOK("from the one with an address"))
        let gx = listRouter({ [self.server("a", "Typed later", nil), self.server("b", "Ready", ok)] }, log: counts)
        guard case .done(let transcript) = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                                         source: .api, localAvailable: true) else {
            return XCTFail("the entry with an address is used")
        }
        XCTAssertEqual(transcript.server?.id, "b")
        XCTAssertNil(counts.snapshot().servers["a"], "an entry without an address is never asked or counted")

        let empty = listRouter({ [] }, log: counts)
        XCTAssertEqual(empty.state(), .ready)
        let event = fallback(empty.transcribe(audioFile: try recording(), model: nil, language: nil,
                                              source: .api, localAvailable: true))
        XCTAssertEqual(event?.reason, "not_configured")
        XCTAssertNil(event?.server)
    }

    func testAServerWithoutASavedKeyIsPassedOver() throws {
        let counts = try log()
        let ok = try endpoint(sttOK())
        let gx = SpeechServerRouter(
            isSelected: { true },
            servers: { [SpeechServer(id: "a", name: "No key", host: "127.0.0.1", port: 18999),
                        SpeechServer(id: "b", name: "Has key", host: ok.host, port: ok.port)] },
            makeClient: { [fast, key] server in
                try SpeechServerClient.configured(server: server, keyStore: MemoryServerKeyStore(keys: ["b": key]),
                                                  limits: fast)
            },
            log: counts, budget: quick)
        guard case .done(let transcript) = gx.transcribe(audioFile: try recording(), model: nil, language: nil,
                                                         source: .api, localAvailable: true) else {
            return XCTFail("the server with a key is used")
        }
        XCTAssertEqual(transcript.server?.id, "b")
        XCTAssertEqual(counts.snapshot().servers["a"]?.failuresByReason, ["not_configured": 1])
    }

    // MARK: Counters from before the list (issue #80)

    func testTheOneServerCountsCarryOverOnceAndTheOldFileIsRemoved() throws {
        let directory = try folder()
        let legacy = directory.appendingPathComponent(ServerFallbackLog.legacyFileName)
        try Data(#"""
        {"doneOnGX":7,"fallbacks":2,"fallbacksByReason":{"timeout":1,"unreachable":1},"recent":[
        {"direction":"retired_direction","gxTried":false,"kind":"tts","localAvailable":true,"reason":"unreachable",
         "source":"read_aloud","time":"2026-11-10T09:00:00Z"}],"routed":9,"schema":1,"since":"2026-11-01T00:00:00Z"}
        """#.utf8).write(to: legacy)
        let file = directory.appendingPathComponent(ServerFallbackLog.fileName)
        let counts = ServerFallbackLog(url: file, notify: false).snapshot()
        XCTAssertEqual(counts.schema, 2)
        XCTAssertEqual(counts.routed, 9)
        XCTAssertEqual(counts.doneOnServer, 7)
        XCTAssertEqual(counts.fallbacks, 2)
        XCTAssertEqual(counts.fallbacksByReason, ["timeout": 1, "unreachable": 1])
        XCTAssertEqual(counts.recent.first?.serverTried, false)
        XCTAssertEqual(counts.recent.first?.direction, .serverToThisMac)
        XCTAssertNil(counts.recent.first?.server)
        XCTAssertEqual(counts.since, ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "read once, then removed")
        XCTAssertEqual(ServerFallbackLog(url: file, notify: false).snapshot(), counts, "saved under the new name")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("gx"), text)
    }

    func testRemovingAServerForgetsOnlyItsOwnCounts() throws {
        let counts = try log()
        let a = SpeechServerRef(id: "a", name: "A"), b = SpeechServerRef(id: "b", name: "B")
        counts.recordServer(a, kind: .stt)
        counts.recordServerFailure(b, reason: "timeout")
        counts.recordServer(b, kind: .tts)
        counts.forget(server: "b")
        let snapshot = counts.snapshot()
        XCTAssertEqual(Array(snapshot.servers.keys), ["a"])
        XCTAssertNil(snapshot.lastServer, "the server that did the last request is gone")
        XCTAssertEqual(snapshot.routed, 2, "the totals stay")
        XCTAssertEqual(snapshot.doneOnServer, 2)
    }
}

final class ServerTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_794_400_000)

    func read() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); current += seconds; lock.unlock()
    }
}

final class ServerNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func add(_ line: String) {
        lock.lock(); stored.append(line); lock.unlock()
    }
}

final class ServerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

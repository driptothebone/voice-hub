import XCTest
@testable import VoiceCore

/// #38: local read-aloud reads long text in parts, in order, with no 12,000 cap.
final class LongReadAloudTests: XCTestCase {
    private func sample(_ count: Int) -> String {
        var text = ""
        var n = 0
        while text.count < count { text += "Sentence \(n) reads some words aloud. "; n += 1 }
        return String(text.prefix(count))
    }

    func testThirtyThousandCharactersAreAcceptedAndSplitLosslessly() {
        let text = sample(30_000)
        XCTAssertTrue(LongReadAloud.accepts(text))
        XCTAssertTrue(LongReadAloud.needsParts(text))
        let parts = LongReadAloud.parts(of: text)
        XCTAssertEqual(parts.joined(), text, "every character once, in order")
        XCTAssertLessThanOrEqual(parts[0].count, LongReadAloud.firstPartCharacters, "speech starts after a short first part")
        XCTAssertTrue(parts.allSatisfy { $0.count <= LongReadAloud.partCharacters && Services.acceptsTTSText($0) })
        XCTAssertGreaterThanOrEqual(parts.count, 10)
    }

    func testShortTextKeepsTheOneShotPath() {
        let text = sample(LongReadAloud.partCharacters)
        XCTAssertFalse(LongReadAloud.needsParts(text))
        XCTAssertEqual(LongReadAloud.parts(of: text), [text])
    }

    func testOnlyAbsurdSizesAreRefused() {
        XCTAssertTrue(LongReadAloud.accepts(String(repeating: "a", count: 200_000)))
        XCTAssertFalse(LongReadAloud.accepts(String(repeating: "a", count: LongReadAloud.maximumCharacters + 1)))
    }

    func testSessionHandsPartsOverInOrderAndStopsOnCancel() {
        let session = LongReadSession()
        let a = URL(fileURLWithPath: "/tmp/a.wav"), b = URL(fileURLWithPath: "/tmp/b.wav")
        XCTAssertTrue(session.waitForRoom(ahead: 2))
        session.push(a); session.push(b)
        XCTAssertEqual(session.next(), .part(a))
        XCTAssertEqual(session.next(), .part(b))
        session.push(nil)
        XCTAssertEqual(session.next(), .failed, "a failed part ends the read with a notice, never skips ahead")
        session.finishProducing()
        XCTAssertEqual(session.next(), .done)
        let other = LongReadSession()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { other.cancel() }
        XCTAssertEqual(other.next(), .cancelled, "Stop wakes a player waiting for the next part")
        XCTAssertFalse(other.waitForRoom(ahead: 1))
    }

    func testPauseHoldsTheNextPart() {
        let session = LongReadSession()
        session.push(URL(fileURLWithPath: "/tmp/a.wav"))
        session.setPaused(true)
        let got = expectation(description: "next after resume")
        DispatchQueue.global().async { _ = session.next(); got.fulfill() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { session.setPaused(false) }
        wait(for: [got], timeout: 3)
    }

    func testServerCapCoversAboutThirtyMinutesAndTheDeadlineScales() {
        XCTAssertEqual(Services.maximumTTSTextCharacters, 32_000)
        XCTAssertEqual(Services.synthesisDeadline(characters: 3_000), 300)
        XCTAssertGreaterThanOrEqual(Services.synthesisDeadline(characters: 32_000), 32_000.0 / 3_000 * 52)
    }

    func testTheSessionKeepsWhereEachPartWasMade() {
        let session = LongReadSession()
        let a = URL(fileURLWithPath: "/tmp/a.wav"), b = URL(fileURLWithPath: "/tmp/b.wav")
        session.push(a, madeOnServer: true)
        session.push(b)
        XCTAssertEqual(session.next(), .part(a, madeOnServer: true))
        XCTAssertEqual(session.next(), .part(b, madeOnServer: false))
    }
}

/// Speech servers + #38 (release 1.6.56): long text with the speech servers selected. The parts
/// go to the server in order; at the first part it cannot make, that part and the
/// rest are read on this Mac (one fallback per read); Stop cancels a part the
/// server is working on. `LongReadPartSource` is the decision `speakLong` runs per
/// part; the AppKit playback around it is checked on the Mac.
final class LongReadOnServerTests: XCTestCase {
    private var server: FakeSpeechServer?
    private var scratch: [URL] = []

    override func tearDown() {
        server?.stop()
        server = nil
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        super.tearDown()
    }

    private let parts = ["Part one. ", "Part two. ", "Part three. ", "Part four."]
    private func speech(_ part: String) -> Data { Data("gx:\(part)".utf8) }
    private func local(_ part: String) -> Data { Data("mac:\(part)".utf8) }
    private let serverDown = ServerAttempt<Data>.useThisMac(fallback: ServerFallbackEvent(
        time: Date(timeIntervalSince1970: 0), direction: .serverToThisMac, kind: .tts, source: .readAloud,
        reason: "unreachable", serverTried: true, localAvailable: true))

    /// Runs `speakLong`'s producer loop over `parts` and returns what each part became.
    private func read(_ source: LongReadPartSource, gx: @escaping (String) -> ServerAttempt<Data>,
                      backup: Bool = true, localCalls: inout [String]) -> [LongReadPartSource.Outcome] {
        var outcomes: [LongReadPartSource.Outcome] = []
        var asked: [String] = []
        for part in parts {
            let made = source.make(part, gx: gx, backupInstalled: { backup },
                                   local: { asked.append($0); return self.local($0) })
            outcomes.append(made)
            guard case .speech = made else { break }
        }
        localCalls = asked
        return outcomes
    }

    func testEveryPartGoesToTheServerInOrderWhileItAnswers() {
        var sent: [String] = []
        var localCalls: [String] = []
        let outcomes = read(LongReadPartSource(routesToServer: true),
                            gx: { sent.append($0); return .done(self.speech($0)) }, localCalls: &localCalls)
        XCTAssertEqual(sent, parts, "each part once, in order")
        XCTAssertEqual(outcomes, parts.map { .speech(speech($0), madeOnServer: true) })
        XCTAssertEqual(localCalls, [], "this Mac synthesizes nothing while the server answers")
    }

    func testAtTheFirstPartTheServerCannotMakeThatPartAndTheRestAreReadOnThisMac() {
        var sent: [String] = []
        var localCalls: [String] = []
        let source = LongReadPartSource(routesToServer: true)
        let outcomes = read(source, gx: { part in
            sent.append(part)
            return part == "Part two. " ? self.serverDown : .done(self.speech(part))
        }, localCalls: &localCalls)
        XCTAssertEqual(sent, ["Part one. ", "Part two. "], "the server is not asked again for later parts")
        XCTAssertEqual(outcomes, [.speech(speech("Part one. "), madeOnServer: true),
                                  .speech(local("Part two. "), madeOnServer: false),
                                  .speech(local("Part three. "), madeOnServer: false),
                                  .speech(local("Part four."), madeOnServer: false)])
        XCTAssertEqual(localCalls, Array(parts.dropFirst()), "no part is skipped or read twice")
        XCTAssertFalse(source.usesServer)
        XCTAssertFalse(source.backupWasMissing)
    }

    func testAFailedServerWithNoBackupHereStopsTheReadWithTheServerNotice() {
        var localCalls: [String] = []
        let source = LongReadPartSource(routesToServer: true)
        let outcomes = read(source, gx: { $0 == "Part three. " ? self.serverDown : .done(self.speech($0)) },
                            backup: false, localCalls: &localCalls)
        XCTAssertEqual(outcomes.last, .backupMissing)
        XCTAssertEqual(outcomes.count, 3, "parts one and two were played; the read stops at part three")
        XCTAssertTrue(source.backupWasMissing)
        XCTAssertEqual(localCalls, [])
    }

    func testThisMacSelectedNeverAsksTheServer() {
        var asked = false
        var localCalls: [String] = []
        let outcomes = read(LongReadPartSource(routesToServer: false),
                            gx: { _ in asked = true; return .done(Data()) }, backup: false, localCalls: &localCalls)
        XCTAssertFalse(asked)
        XCTAssertEqual(localCalls, parts, "unchanged #38 path: every part on this Mac, no backup check")
        XCTAssertEqual(outcomes, parts.map { .speech(local($0), madeOnServer: false) })
    }

    func testAPartCancelledOnTheServerIsNotReadOnThisMac() {
        var localCalls: [String] = []
        let source = LongReadPartSource(routesToServer: true)
        XCTAssertEqual(read(source, gx: { _ in .cancelled }, localCalls: &localCalls), [.cancelled])
        XCTAssertEqual(localCalls, [])
    }

    func testThisMacSpeechFailingEndsTheRead() {
        let source = LongReadPartSource(routesToServer: false)
        XCTAssertEqual(source.make("x", gx: { _ in .done(Data()) }, backupInstalled: { true }, local: { _ in nil }),
                       .failed)
    }

    func testServerPartsArePlayedAtTheSavedSpeedAndThisMacsAsMade() {
        let fast = ReadAloudSnapshot(engine: .kokoro, voice: nil, speed: 1.25, outputDeviceUID: "")
        XCTAssertEqual(LongReadAloud.playbackPlan(path: "/p.wav", madeOnServer: true, snapshot: fast),
                       .defaultOutput(arguments: ["-r", "1.25", "-q", "1", "/p.wav"]))
        XCTAssertEqual(LongReadAloud.playbackPlan(path: "/p.wav", madeOnServer: false, snapshot: fast),
                       .defaultOutput(arguments: ["/p.wav"]), "this Mac already synthesized at 1.25")
        var speaker = fast
        speaker.outputDeviceUID = "speaker-1"
        XCTAssertEqual(LongReadAloud.playbackPlan(path: "/p.wav", madeOnServer: true, snapshot: speaker),
                       .selectedDevice(rate: 1.25))
        XCTAssertEqual(LongReadAloud.playbackPlan(path: "/p.wav", madeOnServer: false, snapshot: speaker),
                       .selectedDevice(rate: nil))
        let normal = ReadAloudSnapshot(engine: .piper, voice: nil, speed: 1.0, outputDeviceUID: "")
        XCTAssertEqual(LongReadAloud.playbackPlan(path: "/p.wav", madeOnServer: true, snapshot: normal),
                       .defaultOutput(arguments: ["/p.wav"]))
    }

    // MARK: Through the real router and client, against a fake server

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("long-read-gx-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(folder)
        return folder
    }

    private func router(port: Int, log: ServerFallbackLog) throws -> SpeechServerRouter {
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: port))
        return SpeechServerRouter(
            isSelected: { true },
            makeClient: {
                SpeechServerClient(endpoint: endpoint, key: "vhk_test0001_fakeSecretForTestsOnly0123456789",
                               limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05))
            },
            log: log, budget: ServerRoutingBudget(sttBase: 2, sttPerAudioSecond: 0, ttsBase: 2, ttsPerCharacter: 0))
    }

    /// A server that makes `goodParts` parts, then gives `failure` to every
    /// later submission (by default 503; `.hang` never answers).
    private func fakeServer(goodParts: Int, then failure: FakeSpeechServer.Answer = FakeSpeechServer.json(503, ["error": "busy"]))
        throws -> FakeSpeechServer {
        let lock = NSLock()
        var submitted = 0
        let fake = try FakeSpeechServer { request in
            switch (request.method, request.path) {
            case ("POST", "/tts"):
                lock.lock(); submitted += 1; let n = submitted; lock.unlock()
                return n <= goodParts ? FakeSpeechServer.json(202, ["id": "job-\(n)", "state": "queued"]) : failure
            case ("GET", let path) where path.hasSuffix("/result"):
                return .reply(status: 200, contentType: "audio/wav", body: ServerAudioFixtures.pcmWAV)
            default:
                let id = request.path.components(separatedBy: "/").last ?? ""
                return FakeSpeechServer.json(200, ["id": id, "state": "done"])
            }
        }
        server = fake
        return fake
    }

    private func submittedTexts(_ fake: FakeSpeechServer) -> [String] {
        fake.requests.filter { $0.method == "POST" && $0.path == "/tts" }.compactMap {
            (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["text"] as? String
        }
    }

    private func gx(_ router: SpeechServerRouter, isCancelled: (() -> Bool)? = nil) -> (String) -> ServerAttempt<Data> {
        { part in
            ServerRouting.synthesizeWav(text: part, engine: .kokoro, voice: "River", source: .readAloud,
                                    localAvailable: true, isCancelled: isCancelled, router: router)
        }
    }

    func testAServerThatStopsMidReadIsAskedOnceAndCountedOnce() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let fake = try fakeServer(goodParts: 2)
        let serverRouter = try router(port: fake.port, log: log)
        var localCalls: [String] = []
        let outcomes = read(LongReadPartSource(routesToServer: true), gx: gx(serverRouter), localCalls: &localCalls)
        XCTAssertEqual(submittedTexts(fake), Array(parts.prefix(3)), "parts one to three were sent, in order")
        XCTAssertEqual(outcomes, [.speech(ServerAudioFixtures.pcmWAV, madeOnServer: true),
                                  .speech(ServerAudioFixtures.pcmWAV, madeOnServer: true),
                                  .speech(local("Part three. "), madeOnServer: false),
                                  .speech(local("Part four."), madeOnServer: false)])
        XCTAssertEqual(localCalls, ["Part three. ", "Part four."])
        let counts = log.snapshot()
        XCTAssertEqual(counts.doneOnServer, 2)
        XCTAssertEqual(counts.fallbacks, 1, "one long read is one backup use")
    }

    func testADeadServerCostsOneConnectAttemptForTheWholeRead() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let serverRouter = try router(port: try FakeSpeechServer.closedPort(), log: log)
        var localCalls: [String] = []
        let started = Date()
        let outcomes = read(LongReadPartSource(routesToServer: true), gx: gx(serverRouter), localCalls: &localCalls)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(localCalls, parts)
        XCTAssertEqual(outcomes, parts.map { .speech(local($0), madeOnServer: false) })
        XCTAssertEqual(log.snapshot().fallbacks, 1)
    }

    func testStopCancelsThePartTheServerIsWorkingOn() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let fake = try fakeServer(goodParts: 0, then: .hang)
        let serverRouter = try router(port: fake.port, log: log)
        let session = LongReadSession()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { session.cancel() }
        let started = Date()
        var ranLocally = false
        let made = LongReadPartSource(routesToServer: true).make(
            "Part one. ", gx: gx(serverRouter, isCancelled: { session.isCancelled }), backupInstalled: { true },
            local: { _ in ranLocally = true; return Data() })
        XCTAssertEqual(made, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.9, "Stop does not wait for the server's budget")
        XCTAssertFalse(ranLocally, "a stopped read is not finished on this Mac")
        XCTAssertEqual(log.snapshot().fallbacks, 0)
    }

    // MARK: Wiring in VoiceAppState (reads the source; the Mac build runs it)

    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// From `function`'s signature to the next member function of the class.
    private func body(of function: String, in text: String) throws -> Substring {
        let start = try XCTUnwrap(text.range(of: function), "\(function) not found")
        let rest = text[start.upperBound...]
        let end = [rest.range(of: "\n    func "), rest.range(of: "\n    private func ")]
            .compactMap { $0?.lowerBound }.min() ?? rest.endIndex
        return rest[..<end]
    }

    func testLongTextIsSplitBeforeTheServerRouteAndStopCancelsBoth() throws {
        let state = try source("Sources/VoiceCore/VoiceAppState.swift")
        let route = try body(of: "func route(text: String, context: String, voice: String? = nil) {", in: state)
        let split = try XCTUnwrap(route.range(of: "if LongReadAloud.needsParts(text) {"))
        let serverRoute = try XCTUnwrap(route.range(of: "if SpeechServerRouter.shared.routesToServer {"))
        XCTAssertLessThan(split.lowerBound, serverRoute.lowerBound, "long text takes the parts path on both machines")
        XCTAssertTrue(route.contains("speakLong(text, context: context, snapshot: snapshot)"))

        let long = try body(of: "private func speakLong(", in: state)
        XCTAssertTrue(long.contains("LongReadPartSource(routesToServer: routesToServer)"))
        XCTAssertTrue(long.contains("isCancelled: { session.isCancelled }"), "Stop reaches a server part in flight")
        XCTAssertFalse(long.contains("ttsEngine"), "the engine comes from the request snapshot")
        XCTAssertFalse(long.contains("forUID: outputDeviceUID"), "the speaker comes from the request snapshot")
        XCTAssertTrue(long.contains("forUID: frozen.outputDeviceUID"))

        let stop = try body(of: "func stopSpeech() {", in: state)
        XCTAssertTrue(stop.contains("token.cancel()"), "Stop cancels a short request waiting on a server")
        XCTAssertTrue(stop.contains("longRead.cancel()"), "Stop cancels a long read")
    }
}

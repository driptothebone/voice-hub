import Foundation
import XCTest
@testable import VoiceCore

/// Review pass 1 of PR #95 (issue #80 PR 3), end to end with the real client
/// and fake Voice Hubs on loopback:
/// 1. a request whose own round learns the server has no model of the kind is
///    not sent there (cold start), and that is a skip, not a failure;
/// 2. a network change or wake that arrives while a round runs is not lost:
///    the running round's answer is dropped and one follow-up round runs.
extension SpeechServerPathRoutingTests {
    static let noSTTModels = #"{"stt":[],"tts":{"kokoro":54,"piper":0}}"#
    static let noKokoroModels = #"{"stt":["large-v3"],"tts":{"kokoro":0,"piper":0}}"#

    func sttUploads(_ hub: FakeVoiceHub) -> Int {
        hub.requests.filter { $0.method == "POST" && $0.path == "/stt" && !$0.body.isEmpty }.count
    }

    func counts(_ app: PathTestApp, _ id: String) -> ServerUseCounts? { app.log.snapshot().servers[id] }

    // MARK: 1. Offers learned by the request's own round

    func testColdSTTWhoseOwnRoundLearnsNoModelIsNotUploadedAndTheNextServerDoesIt() throws {
        let noSTT = try hub(Self.lan)
        noSTT.models = Self.noSTTModels
        try hub(Self.lan2, id: nil)
        let app = try app([Self.bound(), Self.migrated(id: "entry-2", host: Self.lan2)])
        XCTAssertNil(app.paths.offers(for: "entry-1"), "cold: nothing is known before the request")
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.server?.id, "entry-2", "the next server does the speech-to-text")
        XCTAssertEqual(sttUploads(noSTT), 0, "the audio never reached the server that just said it has no model")
        XCTAssertTrue(noSTT.log.contains("GET /server/info"), "it was the request's own round that learned it")
        XCTAssertEqual(app.paths.offers(for: "entry-1")?.speechToText, false)
        // A skip: no failure counted, no cool-down, no fallback to this Mac.
        XCTAssertEqual(counts(app, "entry-1")?.failures ?? 0, 0)
        XCTAssertEqual(app.router.state(), .ready)
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
        // And it is still asked for the kinds it does have.
        XCTAssertEqual(done(app.synthesize())?.server?.id, "entry-1")
    }

    func testColdSTTWhoseOwnRoundLearnsNoModelOnTheOnlyServerIsACountedSkipNotACoolDown() throws {
        let noSTT = try hub(Self.lan)
        noSTT.models = Self.noSTTModels
        let app = try app([Self.bound()])
        let event = fellBack(try app.transcribe())
        XCTAssertEqual(event?.reason, SpeechServerRouter.noModelReason)
        XCTAssertEqual(event?.serverTried, false, "not asked")
        XCTAssertEqual(sttUploads(noSTT), 0)
        XCTAssertEqual(counts(app, "entry-1")?.failures ?? 0, 0, "no server failure recorded")
        XCTAssertEqual(app.router.state(), .ready, "no cool-down: the next request still asks it")
        XCTAssertNotNil(done(app.synthesize()), "read-aloud goes to it at once")
        XCTAssertTrue(noSTT.log.contains("POST /tts"))
    }

    func testColdTTSWhoseOwnRoundLearnsNoVoiceIsNotSentAndTheNextServerDoesIt() throws {
        let noVoice = try hub(Self.lan)
        noVoice.models = Self.noKokoroModels
        try hub(Self.lan2, id: nil)
        let app = try app([Self.bound(), Self.migrated(id: "entry-2", host: Self.lan2)])
        let audio = done(app.synthesize())
        XCTAssertEqual(audio?.server?.id, "entry-2")
        XCTAssertFalse(noVoice.log.contains("POST /tts"), "the text never reached the server that has no voice")
        XCTAssertEqual(counts(app, "entry-1")?.failures ?? 0, 0)
        XCTAssertEqual(app.router.state(), .ready)
        // Warmed control: the same server still does what it offers.
        XCTAssertEqual(done(try app.transcribe())?.server?.id, "entry-1")
        XCTAssertEqual(sttUploads(noVoice), 1)
    }

    func testColdTTSWhoseOwnRoundLearnsNoVoiceOnTheOnlyServerIsACountedSkip() throws {
        let noVoice = try hub(Self.lan)
        noVoice.models = Self.noKokoroModels
        let app = try app([Self.bound()])
        let event = fellBack(app.synthesize())
        XCTAssertEqual(event?.reason, SpeechServerRouter.noModelReason)
        XCTAssertEqual(event?.serverTried, false)
        XCTAssertFalse(noVoice.log.contains("POST /tts"))
        XCTAssertEqual(app.router.state(), .ready)
    }

    func testColdRequestWhoseOwnRoundLearnsTheKindIsOfferedSubmitsOnceControl() throws {
        let offering = try hub(Self.lan)
        let app = try app([Self.bound()])
        XCTAssertEqual(done(try app.transcribe())?.server?.id, "entry-1")
        XCTAssertEqual(sttUploads(offering), 1)
        XCTAssertEqual(done(app.synthesize())?.server?.id, "entry-1")
        XCTAssertEqual(offering.log.filter { $0 == "POST /tts" }.count, 1)
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
    }

    func testColdRequestWithNoServerInfoIsAskedAndFallsThroughOnFailureControl() throws {
        // Its `/server/info` says nothing readable: offers stay unknown, so it
        // is asked (as in #85) and falls through to the next server on failure.
        let silent = try hub(Self.lan)
        silent.info = .garbage
        silent.dropsSpeech = true
        try hub(Self.lan2, id: nil)
        let app = try app([Self.bound(), Self.migrated(id: "entry-2", host: Self.lan2)])
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.server?.id, "entry-2")
        XCTAssertNil(app.paths.offers(for: "entry-1"), "still unknown after the round")
        XCTAssertEqual(sttUploads(silent), 1, "asked once, as in #85")
        XCTAssertEqual(counts(app, "entry-1")?.failures, 1, "the failure after sending is counted, unlike a skip")
    }

    func testAWarmedNoModelServerStaysSkippedWithoutAnotherRoundControl() throws {
        let noSTT = try hub(Self.lan)
        noSTT.models = Self.noSTTModels
        try hub(Self.lan2, id: nil)
        let app = try app([Self.bound(), Self.migrated(id: "entry-2", host: Self.lan2)])
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        let infoBefore = noSTT.log.filter { $0 == "GET /server/info" }.count
        XCTAssertEqual(done(try app.transcribe())?.server?.id, "entry-2")
        XCTAssertEqual(noSTT.log.filter { $0 == "GET /server/info" }.count, infoBefore, "warmed: no round for the skip")
        XCTAssertEqual(sttUploads(noSTT), 0)
    }

    // MARK: 2. A network change or wake while a round runs

    /// Holds the first keyed dial (`/server/info` of a bound round, the key
    /// check of an unbound one) until released, so a round is caught midway.
    final class DialGate {
        let entered = DispatchSemaphore(value: 0)
        private let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var armed = true

        func holdIfArmed() {
            lock.lock(); let hold = armed; armed = false; lock.unlock()
            guard hold else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 15)
        }

        func open() { release.signal() }
    }

    func gatedPaths(_ app: PathTestApp, _ gate: DialGate) -> SpeechServerPaths {
        let network = network!, store = app.store, keys = app.keys
        return SpeechServerPaths(
            isSelected: { store.load().location == .servers },
            servers: { store.load().servers },
            store: store,
            loadKey: { try? keys.loadKey(server: $0) },
            dial: { endpoint, key, limits in
                if key != nil { gate.holdIfArmed() }
                return network.dial(endpoint, key, limits)
            },
            environment: { network.currentEnvironment })
    }

    /// Waits until no round has run for a moment (a follow-up starts just
    /// after the stale round ends, so one idle look is not enough).
    func settled(_ paths: SpeechServerPaths, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(15)
        var idleLooks = 0
        while Date() < deadline {
            idleLooks = paths.isRoundRunning ? 0 : idleLooks + 1
            if idleLooks >= 8 { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("rounds did not settle", file: file, line: line)
    }

    func healthCount(_ hub: FakeVoiceHub) -> Int { hub.log.filter { $0 == "GET /health" }.count }

    /// Two hubs of one server: the LAN one answers `/health` and then goes
    /// away while a round is held, the Tailscale one is always there.
    private func heldRound() throws -> (app: PathTestApp, paths: SpeechServerPaths, gate: DialGate,
                                        lan: FakeVoiceHub, tailscale: FakeVoiceHub) {
        let lan = try hub(Self.lan)
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = gatedPaths(app, gate)
        paths.networkChanged()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success, "the round is held after the LAN health answer")
        XCTAssertEqual(healthCount(lan), 1)
        return (app, paths, gate, lan, tailscale)
    }

    func testAWakeDuringARunningRoundRunsOneFollowUpAndTheStaleAnswerIsDropped() throws {
        let (app, paths, gate, lan, tailscale) = try heldRound()
        // The Mac went to sleep and woke: the LAN address is gone now (same network fingerprint).
        lan.up = false
        paths.networkChanged()
        paths.networkChanged()
        paths.networkChanged()
        XCTAssertFalse(network.dialledHosts().contains(Self.tailscale), "no second round starts next to the running one")
        gate.open()
        settled(paths)
        // The old round came back "ready via the LAN"; it was started before the wake and is not trusted.
        guard case .ready(let via, _) = paths.status(for: "entry-1") else { return XCTFail("\(paths.status(for: "entry-1"))") }
        XCTAssertEqual(via, ServerPath(host: Self.tailscale, step: .tailscale), "the follow-up round found the LAN gone")
        XCTAssertEqual(healthCount(tailscale), 1, "one follow-up round (the first to reach Tailscale), not one per change")
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkA, host: Self.tailscale)],
                       "the stale round remembered no path")
        // The once-a-minute tick does not need to repair anything.
        paths.maintenance()
        settled(paths)
        XCTAssertEqual(healthCount(tailscale), 1)
        guard case .ready(let still, _) = paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(still.step, .tailscale)
        XCTAssertNil(ServerPathRules.failureText(paths.status(for: "entry-1"), server: "speech-box", platform: nil, bound: true))
    }

    func testARequestAfterAWakeDuringARunningRoundGoesToTheLivePathAndTheCountersKeepTheID() throws {
        let (app, paths, gate, lan, tailscale) = try heldRound()
        lan.up = false
        paths.networkChanged()
        gate.open()
        settled(paths)
        let router = SpeechServerRouter(
            isSelected: { true }, servers: { app.store.load().servers },
            makeClient: { _ in throw SpeechServerError.notConfigured },
            log: app.log, now: app.clock.read, paths: paths)
        let clip = try app.recording()
        let transcript = done(offMain { router.transcribe(audioFile: clip, model: "large-v3", language: "en",
                                                          source: .api, localAvailable: true) })
        XCTAssertEqual(transcript?.server?.id, "entry-1")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /stt" }.count, 1)
        XCTAssertEqual(counts(app, "entry-1")?.done, 1, "counters stay with the same id")
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
        settled(paths)
    }

    func testANetworkChangeThereAndBackDuringARunningRoundIsNotTrustedAsTheSameNetwork() throws {
        let (app, paths, gate, lan, tailscale) = try heldRound()
        // A -> B -> A while the round (started on A) is held; the LAN host died meanwhile.
        lan.up = false
        network.setEnvironment(.init(fingerprint: Self.networkB, hasTailscale: true))
        paths.networkChanged()
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
        paths.networkChanged()
        gate.open()
        settled(paths)
        guard case .ready(let via, _) = paths.status(for: "entry-1") else { return XCTFail("\(paths.status(for: "entry-1"))") }
        XCTAssertEqual(via.step, .tailscale, "the round that began before B is not the answer for A")
        XCTAssertEqual(healthCount(tailscale), 1, "one follow-up round for the two changes")
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkA, host: Self.tailscale)])
        paths.maintenance()
        settled(paths)
        XCTAssertEqual(healthCount(tailscale), 1, "A is checked: the tick starts nothing")
    }

    func testAChangeWhileAHeldRoundRunsOnAnotherNetworkLeavesNothingOfTheOldNetworkControl() throws {
        let (app, paths, gate, lan, _) = try heldRound()
        // The Mac moves to network B for good while the round for A is held (the LAN address still answers there).
        network.setEnvironment(.init(fingerprint: Self.networkB, hasTailscale: true))
        paths.networkChanged()
        gate.open()
        settled(paths)
        XCTAssertEqual(healthCount(lan), 2, "the round for A, then one for B")
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkB, host: Self.lan)],
                       "only network B's round is remembered, none for A")
    }

    func testWithoutAnOverlappingChangeARoundIsTrustedAndNoFollowUpRunsControl() throws {
        let lan = try hub(Self.lan)
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = gatedPaths(app, gate)
        paths.networkChanged()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        gate.open()
        settled(paths)
        guard case .ready(let via, _) = paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(via.step, .localNetwork)
        XCTAssertEqual(healthCount(lan), 1, "exactly one round")
        XCTAssertEqual(healthCount(tailscale), 0, "the LAN answered: Tailscale is never dialled")
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkA, host: Self.lan)])
        // Two changes with no round running: one new round each time, none overlapping.
        paths.networkChanged()
        settled(paths)
        paths.networkChanged()
        settled(paths)
        XCTAssertEqual(healthCount(lan), 3)
        paths.maintenance()
        settled(paths)
        XCTAssertEqual(healthCount(lan), 3, "checked on this network: the tick starts nothing")
    }

    func testAFollowUpIsNotStartedForAnEntryRemovedWhileItsRoundRan() throws {
        let (app, paths, gate, lan, tailscale) = try heldRound()
        lan.up = false
        paths.networkChanged()
        try app.store.save(SpeechServerSettings(location: .servers, servers: []))
        gate.open()
        settled(paths)
        XCTAssertFalse(network.dialledHosts().contains(Self.tailscale), "nothing left to check: no follow-up round")
    }

    // MARK: 3. A request's own round overtaken by a change (review pass 2)

    /// Holds the first `/health` dial (no key) until released, so a cold
    /// request's own round is caught before it learns anything.
    func healthGatedPaths(_ app: PathTestApp, _ gate: DialGate, change: (() -> Void)? = nil) -> SpeechServerPaths {
        let network = network!, store = app.store, keys = app.keys
        return SpeechServerPaths(
            isSelected: { store.load().location == .servers },
            servers: { store.load().servers },
            store: store,
            loadKey: { try? keys.loadKey(server: $0) },
            dial: { endpoint, key, limits in
                if key == nil { gate.holdIfArmed(); change?() }
                return network.dial(endpoint, key, limits)
            },
            environment: { network.currentEnvironment })
    }

    func router(_ app: PathTestApp, _ paths: SpeechServerPaths) -> SpeechServerRouter {
        SpeechServerRouter(isSelected: { true }, servers: { app.store.load().servers },
                           makeClient: { _ in throw SpeechServerError.notConfigured },
                           log: app.log, now: app.clock.read, paths: paths)
    }

    /// The LAN host is gone and this Mac has no Tailscale yet; the request's
    /// own round is held on its LAN `/health`. With `change`, Tailscale comes
    /// up and the change is delivered while it is held.
    private func overtakenRequest<Value>(change: Bool, _ request: @escaping (SpeechServerRouter) -> ServerAttempt<Value>)
        throws -> (app: PathTestApp, paths: SpeechServerPaths, router: SpeechServerRouter, tailscale: FakeVoiceHub,
                   attempt: ServerAttempt<Value>?) {
        try hub(Self.lan).up = false
        let tailscale = try hub(Self.tailscale)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: !change))
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = healthGatedPaths(app, gate)
        let router = router(app, paths)
        let finished = expectation(description: "request finished")
        let box = NSLock()
        var attempt: ServerAttempt<Value>?
        DispatchQueue.global().async {
            let value = request(router)
            box.lock(); attempt = value; box.unlock()
            finished.fulfill()
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success, "the request's own round is held")
        if change {
            network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
            paths.networkChanged()
        }
        gate.open()
        wait(for: [finished], timeout: 20)
        settled(paths)
        box.lock(); defer { box.unlock() }
        return (app, paths, router, tailscale, attempt)
    }

    private func assertTheLiveTailscalePathServed(_ app: PathTestApp, _ paths: SpeechServerPaths, _ router: SpeechServerRouter,
                                                  _ tailscale: FakeVoiceHub, file: StaticString = #filePath, line: UInt = #line) {
        guard case .ready(let via, _) = paths.status(for: "entry-1") else {
            return XCTFail("\(paths.status(for: "entry-1"))", file: file, line: line)
        }
        XCTAssertEqual(via, ServerPath(host: Self.tailscale, step: .tailscale), file: file, line: line)
        XCTAssertEqual(router.state(), .ready, "no 30-second cool-down from the discarded round", file: file, line: line)
        XCTAssertEqual(app.log.snapshot().fallbacks, 0, "nothing fell back to this Mac", file: file, line: line)
        XCTAssertEqual(counts(app, "entry-1")?.failures ?? 0, 0, "no failure counted", file: file, line: line)
        XCTAssertEqual(healthCount(tailscale), 1, "one round after the change reached Tailscale, not one per waiter",
                       file: file, line: line)
    }

    func testAColdSTTWhoseOwnRoundIsOvertakenByAChangeIsSentOnTheFollowUpsPath() throws {
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("vhp3-clip-\(UUID().uuidString).wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: clip)
        defer { try? FileManager.default.removeItem(at: clip) }
        let (app, paths, router, tailscale, attempt) = try overtakenRequest(change: true) {
            $0.transcribe(audioFile: clip, model: "large-v3", language: "en", source: .api, localAvailable: true)
        }
        XCTAssertEqual(done(try XCTUnwrap(attempt))?.server?.id, "entry-1",
                       "the request takes the post-change round's answer, not its own discarded one")
        XCTAssertEqual(sttUploads(tailscale), 1)
        assertTheLiveTailscalePathServed(app, paths, router, tailscale)
        // The next request goes straight to the verified path, with no new round.
        XCTAssertEqual(done(offMain { router.transcribe(audioFile: clip, model: "large-v3", language: "en", source: .api,
                                                        localAvailable: true) })?.server?.id, "entry-1")
        XCTAssertEqual(sttUploads(tailscale), 2)
        XCTAssertEqual(healthCount(tailscale), 1)
    }

    func testAColdTTSWhoseOwnRoundIsOvertakenByAChangeIsSentOnTheFollowUpsPath() throws {
        let speech = ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: nil, format: "wav")
        let (app, paths, router, tailscale, attempt) = try overtakenRequest(change: true) {
            $0.synthesize(speech, source: .api, localAvailable: true)
        }
        XCTAssertEqual(done(try XCTUnwrap(attempt))?.server?.id, "entry-1")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /tts" }.count, 1)
        assertTheLiveTailscalePathServed(app, paths, router, tailscale)
        XCTAssertEqual(done(offMain { router.synthesize(speech, source: .api, localAvailable: true) })?.server?.id, "entry-1")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /tts" }.count, 2)
    }

    func testAColdRequestWithTailscaleAlreadyUpRunsOneRoundControl() throws {
        let speech = ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: nil, format: "wav")
        let (app, paths, router, tailscale, attempt) = try overtakenRequest(change: false) {
            $0.synthesize(speech, source: .api, localAvailable: true)
        }
        XCTAssertEqual(done(try XCTUnwrap(attempt))?.server?.id, "entry-1")
        assertTheLiveTailscalePathServed(app, paths, router, tailscale)
    }

    func testAColdRequestWithNoPathAfterTheChangeStillFallsBackOnce() throws {
        // Control: the post-change round finds nothing either, so the request
        // fails once, with that round's (current) answer.
        try hub(Self.lan).up = false
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = healthGatedPaths(app, gate)
        let router = router(app, paths)
        let finished = expectation(description: "request finished")
        var attempt: ServerAttempt<ServerSynthesizedAudio>?
        DispatchQueue.global().async {
            attempt = router.synthesize(ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: nil, format: "wav"),
                                        source: .api, localAvailable: true)
            finished.fulfill()
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        paths.networkChanged()
        gate.open()
        wait(for: [finished], timeout: 20)
        settled(paths)
        XCTAssertNotNil(fellBack(try XCTUnwrap(attempt)))
        XCTAssertEqual(app.log.snapshot().fallbacks, 1, "one request, one fallback")
    }

    func testSettingsTestOvertakenByAChangeReturnsThePostChangeAnswer() throws {
        try hub(Self.lan).up = false
        let tailscale = try hub(Self.tailscale)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: false))
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = healthGatedPaths(app, gate)
        let server = try XCTUnwrap(app.saved)
        let finished = expectation(description: "check finished")
        var result: ServerRoundResult?
        DispatchQueue.global().async { result = paths.check(server); finished.fulfill() }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
        paths.networkChanged()
        gate.open()
        wait(for: [finished], timeout: 20)
        settled(paths)
        XCTAssertEqual(result?.outcome, .ready(via: ServerPath(host: Self.tailscale, step: .tailscale)))
        XCTAssertEqual(healthCount(tailscale), 1, "the follow-up round is the Test's answer: no extra round")
    }

    func testACancelledRequestWhoseOwnRoundWentStaleSendsNothingAndRunsNoOtherRound() throws {
        try hub(Self.lan).up = false
        let tailscale = try hub(Self.tailscale)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: false))
        let app = try app([Self.bound()])
        let gate = DialGate()
        let paths = healthGatedPaths(app, gate)
        let server = try XCTUnwrap(app.saved)
        let cancel = NSLock()
        var cancelled = false
        let finished = expectation(description: "request finished")
        var thrown: Error?
        var sent = false
        DispatchQueue.global().async {
            do {
                _ = try paths.perform(server, isCancelled: { cancel.lock(); defer { cancel.unlock() }; return cancelled }) {
                    sent = true
                    return try $0.health()
                }
            } catch { thrown = error }
            finished.fulfill()
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
        cancel.lock(); cancelled = true; cancel.unlock()
        paths.networkChanged()
        gate.open()
        wait(for: [finished], timeout: 20)
        settled(paths)
        XCTAssertEqual(thrown as? SpeechServerError, .cancelled)
        XCTAssertFalse(sent, "nothing is sent for a cancelled request")
        XCTAssertEqual(healthCount(tailscale), 1, "only the follow-up round; the request ran no round of its own")
    }

    func testARequestOnANetworkThatKeepsChangingStillReturnsAndRoundsSettle() throws {
        try hub(Self.lan).up = false
        try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let gate = DialGate()
        gate.open() // nothing is held: every early `/health` dial delivers a change instead
        let changes = NSLock()
        var left = 12
        var holder: SpeechServerPaths?
        let paths = healthGatedPaths(app, gate) {
            changes.lock(); let fire = left > 0; left -= 1; let target = holder; changes.unlock()
            if fire { target?.networkChanged() }
        }
        changes.lock(); holder = paths; changes.unlock()
        let router = router(app, paths)
        let started = Date()
        let attempt = offMain { router.synthesize(ServerSpeechRequest(text: "Hello", engine: "kokoro", voice: nil, format: "wav"),
                                                  source: .api, localAvailable: true) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 30, "bounded: a flapping network cannot hold a request")
        settled(paths)
        if case .done = attempt {} else { XCTAssertNotNil(fellBack(attempt)) }
        XCTAssertFalse(paths.isRoundRunning)
    }

    /// Every background follow-up is invalidated too,
    /// so the request only ever waits; one deadline still bounds it all.
    func testARequestWaitingOnBackgroundFollowUpsThatAllGoStaleIsBoundedByOneDeadline() throws {
        var server = Self.bound()
        server.addresses = [ServerAddressRecord(host: Self.lan, network: .lan, source: .server)]
        let service = ScriptedServerService()
        service.healthAnswer = .failure(.unreachable)
        let state = NSLock()
        var flapping = true, invalidated = 0, warnings: [String] = [], requestReads = 0
        var paths: SpeechServerPaths!
        let marker = "vhp3-flapping-request"
        paths = SpeechServerPaths(isSelected: { true }, servers: { [server] }, store: nil,
            loadKey: { _ in PathTestApp.key },
            dial: { _, _, _ in
                Thread.sleep(forTimeInterval: 0.4)
                state.lock(); let fire = flapping; if fire { invalidated += 1 }; state.unlock()
                if fire { paths.networkChanged() }
                return service
            },
            environment: {
                // After its own first round, the request reads state only once
                // the next background follow-up has claimed the server, so it
                // only ever waits (the reviewer's scheduling).
                if Thread.current.threadDictionary[marker] as? Bool == true {
                    state.lock(); requestReads += 1; let yield = requestReads > 2; state.unlock()
                    if yield { Thread.sleep(forTimeInterval: 0.1) }
                }
                return .init(fingerprint: Self.networkA, hasTailscale: false)
            },
            rounds: DispatchQueue(label: "vhp3-flapping-followups"),
            diagnostics: { line in state.lock(); warnings.append(line); state.unlock() },
            requestWait: Self.flappingRequestWait)
        let started = Date()
        var thrown: Error?
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            Thread.current.threadDictionary[marker] = true
            defer { Thread.current.threadDictionary.removeObject(forKey: marker); finished.signal() }
            do { _ = try paths.perform(server, isCancelled: nil) { try $0.health() } } catch { thrown = error }
        }
        let bounded = finished.wait(timeout: .now() + 12)
        let elapsed = Date().timeIntervalSince(started)
        state.lock(); flapping = false; state.unlock()
        if bounded != .success { _ = finished.wait(timeout: .now() + 10) }
        state.lock(); flapping = false; let rounds = invalidated; let lines = warnings; state.unlock()
        settled(paths)
        XCTAssertLessThan(elapsed, 6, "one 3 s deadline for the whole wait (plus at most one in-flight round)")
        XCTAssertGreaterThan(rounds, Self.staleRetriesForTests, "the request outlived more stale rounds than its own retry budget")
        XCTAssertNotNil(thrown, "it falls back instead of waiting for ever")
        XCTAssertTrue(lines.contains { $0.contains("no check finished on a steady network") || $0.contains("kept changing") }, "\(lines)")
        XCTAssertFalse(paths.isRoundRunning)
    }

    private static let staleRetriesForTests = 3
    private static let flappingRequestWait: TimeInterval = 3

    // MARK: 4. A stale own round past its retries (#97)

    /// Paths whose request rounds are the request's own: not selected, so a
    /// change starts no background round and no follow-up, and the request
    /// runs every next round itself. Each of the first `changes` keyless
    /// (`/health`) dials sleeps `delay`, then delivers a network change, so
    /// that round is stale when it ends.
    private func staleOwnRoundPaths(_ app: PathTestApp, changes: Int, delay: TimeInterval = 0,
                                    requestWait: TimeInterval = SpeechServerPaths.longestRound,
                                    diagnostics: @escaping (String) -> Void) -> SpeechServerPaths {
        let network = network!, store = app.store, keys = app.keys
        let lock = NSLock()
        var left = changes
        var holder: SpeechServerPaths?
        let paths = SpeechServerPaths(
            isSelected: { false },
            servers: { store.load().servers },
            store: store,
            loadKey: { try? keys.loadKey(server: $0) },
            dial: { endpoint, key, limits in
                let service = network.dial(endpoint, key, limits)
                if key == nil {
                    lock.lock(); let fire = left > 0; left -= 1; let target = holder; lock.unlock()
                    if fire {
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        target?.networkChanged()
                    }
                }
                return service
            },
            environment: { network.currentEnvironment },
            diagnostics: diagnostics,
            requestWait: requestWait)
        lock.lock(); holder = paths; lock.unlock()
        return paths
    }

    private struct StaleRun {
        var thrown: Error?
        var sent = false
        var lines: [String] = []
        var elapsed: TimeInterval = 0
    }

    /// One `perform` on the LAN hub (Tailscale off), with the given changes.
    private func staleOwnRoundRequest(changes: Int, delay: TimeInterval = 0, requestWait: TimeInterval = SpeechServerPaths.longestRound,
                                      key: String? = PathTestApp.key) throws -> (run: StaleRun, lan: FakeVoiceHub,
                                                                               paths: SpeechServerPaths) {
        let lan = try hub(Self.lan, key: key)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: false))
        let app = try app([Self.bound()])
        let box = NSLock()
        var run = StaleRun()
        let paths = staleOwnRoundPaths(app, changes: changes, delay: delay, requestWait: requestWait) { line in
            box.lock(); run.lines.append(line); box.unlock()
        }
        let server = try XCTUnwrap(app.saved)
        let started = Date()
        let finished = expectation(description: "request finished")
        DispatchQueue.global().async {
            do {
                _ = try paths.perform(server, isCancelled: nil) { service -> Bool in
                    box.lock(); run.sent = true; box.unlock()
                    _ = try service.health()
                    return true
                }
            } catch {
                box.lock(); run.thrown = error; box.unlock()
            }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 40)
        settled(paths)
        box.lock(); defer { box.unlock() }
        run.elapsed = Date().timeIntervalSince(started)
        return (run, lan, paths)
    }

    /// Reviewer control 1 (budget): every one of the request's own rounds
    /// goes stale, 1 + 3 retries. The last one came back "ready via the
    /// LAN", but it is as stale as the others: the request is unreachable
    /// (and falls back), nothing is sent on that path.
    func testAStaleOwnRoundPastItsRetryBudgetIsUnreachableNotItsReadyAnswer() throws {
        let (run, lan, paths) = try staleOwnRoundRequest(changes: 100)
        XCTAssertEqual(healthCount(lan), Self.staleRetriesForTests + 1, "its own round, then the whole retry budget")
        XCTAssertEqual(run.thrown as? SpeechServerError, .unreachable, "\(String(describing: run.thrown))")
        XCTAssertFalse(run.sent, "nothing is sent on a path only a stale round found")
        XCTAssertTrue(run.lines.contains { $0.contains("kept changing during 4 checks") }, "\(run.lines)")
        XCTAssertLessThan(run.elapsed, SpeechServerPaths.longestRound, "bounded")
        if case .ready = paths.status(for: "entry-1") {
            XCTFail("a stale round never sets a ready status: \(paths.status(for: "entry-1"))")
        }
    }

    /// The same with a key refusal: a stale refusal is not this network's
    /// answer either, so it is no refusal (`unauthorized`) but unreachable.
    func testAStaleOwnRoundPastItsRetryBudgetIsUnreachableNotItsKeyRefusal() throws {
        let (run, lan, _) = try staleOwnRoundRequest(changes: 100, key: "vhk_test0009_aKeyTheHubWantsThatIsNotOurs01234")
        XCTAssertEqual(healthCount(lan), Self.staleRetriesForTests + 1)
        XCTAssertEqual(run.thrown as? SpeechServerError, .unreachable, "\(String(describing: run.thrown))")
        XCTAssertFalse(run.sent)
        XCTAssertTrue(run.lines.contains { $0.contains("kept changing") }, "\(run.lines)")
    }

    /// Reviewer control 2 (deadline): the request's first own round takes
    /// longer than the whole call's one deadline and goes stale. No retry
    /// is left, and its "ready via the LAN" is not returned either.
    func testAStaleOwnRoundPastTheOneDeadlineIsUnreachableNotItsReadyAnswer() throws {
        let wait: TimeInterval = 2
        let (run, lan, _) = try staleOwnRoundRequest(changes: 100, delay: wait + 0.5, requestWait: wait)
        XCTAssertEqual(healthCount(lan), 1, "past the deadline: no retry")
        XCTAssertEqual(run.thrown as? SpeechServerError, .unreachable, "\(String(describing: run.thrown))")
        XCTAssertFalse(run.sent)
        XCTAssertTrue(run.lines.contains { $0.contains("kept changing during 1 checks") }, "\(run.lines)")
        XCTAssertLessThan(run.elapsed, wait + 6, "one deadline for the whole call, plus the one round in flight")
    }

    /// Control: with no change, the request's own fresh round is used as it
    /// came back, and the request is sent on its path.
    func testAFreshOwnRoundStillReturnsItsAnswerControl() throws {
        let (run, lan, paths) = try staleOwnRoundRequest(changes: 0)
        XCTAssertNil(run.thrown)
        XCTAssertTrue(run.sent)
        XCTAssertEqual(healthCount(lan), 2, "one round, then the request's own `/health`")
        XCTAssertFalse(run.lines.contains { $0.contains("kept changing") }, "\(run.lines)")
        guard case .ready(let via, _) = paths.status(for: "entry-1") else { return XCTFail("\(paths.status(for: "entry-1"))") }
        XCTAssertEqual(via.step, .localNetwork)
    }

    /// Control: a stale own round with retries left is still retried, and
    /// the fresh retry's answer is used.
    func testAStaleOwnRoundWithRetriesLeftIsRetriedControl() throws {
        try assertRetriedThenUsed(changes: 1)
    }

    /// Control at the edge: the last retry of the budget is fresh and used.
    func testAStaleOwnRoundWhoseLastRetryIsFreshUsesItControl() throws {
        try assertRetriedThenUsed(changes: Self.staleRetriesForTests)
    }

    private func assertRetriedThenUsed(changes: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let (run, lan, _) = try staleOwnRoundRequest(changes: changes)
        XCTAssertNil(run.thrown, "\(changes) stale", file: file, line: line)
        XCTAssertTrue(run.sent, "\(changes) stale", file: file, line: line)
        XCTAssertEqual(healthCount(lan), changes + 2, "\(changes) stale rounds, one fresh one, then the request",
                       file: file, line: line)
        XCTAssertFalse(run.lines.contains { $0.contains("kept changing") }, "\(run.lines)", file: file, line: line)
    }

    // MARK: Sources

    func testTheRoundOwnershipAndTheOfferRecheckAreWiredInTheSources() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/VoiceCore")
        let paths = try String(contentsOf: sources.appendingPathComponent("SpeechServerPaths.swift"), encoding: .utf8)
        let router = try String(contentsOf: sources.appendingPathComponent("SpeechServerRouter.swift"), encoding: .utf8)
        for needle in ["generation += 1", "generation != startedAt", "followUpRound(server.id)",
                       "let stale = finish(server, run, env: env, generation: generation, group: group, partial:",
                       "reuse || staleRounds > 0",
                       "throw KindNotOffered()", "memory[id]?.checkedOn = nil"] {
            XCTAssertTrue(paths.contains(needle), needle)
        }
        for needle in ["paths.perform(server, offered: offered", "catch is SpeechServerPaths.KindNotOffered"] {
            XCTAssertTrue(router.contains(needle), needle)
        }
        XCTAssertFalse(router.contains("startCooldown(server.id, \"no_model\")"))
    }
}

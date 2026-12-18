import XCTest
@testable import VoiceCore

/// Speech servers (issues #55, #80): the popover's speech line, the Dashboard's origin
/// label and backup-use count. Foundation only.
final class ServerSpeechStatusTests: XCTestCase {

    // MARK: - Speech line

    func testTheLineIsShownOnlyWhileTheServerIsChosenAndSomethingIsKnown() {
        XCTAssertNil(ServerSpeechLine.resolve(selected: false, serverServing: true, localAvailable: true),
                     "This Mac chosen: no line, the footer is unchanged")
        XCTAssertNil(ServerSpeechLine.resolve(selected: false, serverServing: nil, localAvailable: false))
        XCTAssertNil(ServerSpeechLine.resolve(selected: true, serverServing: nil, localAvailable: true),
                     "nothing known yet: no guess")
        XCTAssertEqual(ServerSpeechLine.resolve(selected: true, serverServing: true, servingName: "Studio Linux",
                                                localAvailable: false), .server("Studio Linux"))
        XCTAssertEqual(ServerSpeechLine.resolve(selected: true, serverServing: true, localAvailable: false),
                       .server("Speech server"), "no name known: the generic words")
        XCTAssertEqual(ServerSpeechLine.resolve(selected: true, serverServing: false, localAvailable: true), .thisMacBackup)
        XCTAssertEqual(ServerSpeechLine.resolve(selected: true, serverServing: false, localAvailable: false), .offline)
    }

    func testTheLineSaysOneOfTheThreeAgreedPhrases() {
        XCTAssertEqual(ServerSpeechLine.server("Studio Linux").title, "Speech: Studio Linux")
        XCTAssertEqual(ServerSpeechLine.thisMacBackup.title, "Speech: This Mac (backup)")
        XCTAssertEqual(ServerSpeechLine.offline.title, "Speech: Offline")
    }

    // MARK: - Origin label

    func testEachTranscriptSaysWhereItWasMadeAndUnknownStaysUnlabelled() {
        XCTAssertEqual(TranscriptOrigin.server.caption(time: "2 min ago", server: "Studio Linux"), "2 min ago · on Studio Linux")
        XCTAssertEqual(TranscriptOrigin.server.caption(time: "2 min ago"), "2 min ago · on a speech server",
                       "made before servers had names: no invented name")
        XCTAssertEqual(TranscriptOrigin.thisMac.caption(time: "2 min ago"), "2 min ago · on this Mac")
        XCTAssertEqual(TranscriptOrigin.unknown.caption(time: "2 min ago"), "2 min ago",
                       "a transcript from before speech servers gets no invented origin")
        XCTAssertNil(TranscriptOrigin.unknown.label(server: nil))
    }

    // MARK: - Backup use

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ age: TimeInterval) -> ServerFallbackEvent {
        ServerFallbackEvent(time: now.addingTimeInterval(-age), direction: .serverToThisMac, kind: .stt,
                        source: .dictation, reason: "unreachable", serverTried: true, localAvailable: true)
    }

    private func counts(_ events: [ServerFallbackEvent], doneOnServer: Int = 0) -> ServerRoutingCounts {
        var counts = ServerRoutingCounts(since: now.addingTimeInterval(-30 * 86_400))
        counts.recent = events
        counts.fallbacks = events.count
        counts.doneOnServer = doneOnServer
        counts.routed = events.count + doneOnServer
        return counts
    }

    func testBackupUseCountsOnlyTheLastSevenDays() {
        let use = ServerBackupUse.lastWeek(counts([event(8 * 86_400), event(7 * 86_400), event(6 * 86_400),
                                               event(3600), event(10)]), now: now)
        XCTAssertEqual(use, ServerBackupUse(count: 3, atLeast: false), "exactly 7 days ago is outside")
        XCTAssertEqual(use.countText, "3")
        XCTAssertEqual(ServerBackupUse.lastWeek(counts([]), now: now), .none)
        XCTAssertEqual(ServerBackupUse.lastWeek(counts([event(9 * 86_400)]), now: now).count, 0)
    }

    func testAFullLogInsideTheWindowIsShownAsAtLeast() {
        let full = (0..<ServerRoutingCounts.recentLimit).map { event(TimeInterval(ServerRoutingCounts.recentLimit - $0)) }
        let use = ServerBackupUse.lastWeek(counts(full), now: now)
        XCTAssertEqual(use.count, ServerRoutingCounts.recentLimit)
        XCTAssertTrue(use.atLeast, "older fallbacks may have been dropped from the log")
        XCTAssertEqual(use.countText, "\(ServerRoutingCounts.recentLimit)+")

        let reachesBack = [event(8 * 86_400)] + full.dropFirst()
        XCTAssertFalse(ServerBackupUse.lastWeek(counts(Array(reachesBack)), now: now).atLeast,
                       "the log reaches past the window, so the count is exact")
    }

    func testTheBackupLineCarriesTheCount() {
        XCTAssertTrue(ServerBackupUse(count: 3, atLeast: false).text.hasSuffix("3"))
        XCTAssertTrue(ServerBackupUse(count: 100, atLeast: true).text.hasSuffix("100+"))
    }

    // MARK: - Health check

    func testTheCheckNeedsBothEnginesAndAnAcceptedKey() {
        XCTAssertFalse(ServerSpeechCheck.canServe(nil), "not set up")
        XCTAssertTrue(ServerSpeechCheck.canServe(FakeStatusService()))
        XCTAssertTrue(ServerSpeechCheck.canServe(FakeStatusService(health: .success(Self.health(kokoro: false, piper: true)))))
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(health: .failure(.unreachable))))
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(health: .failure(.timeout))))
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(health: .success(Self.health(whisper: false)))),
                       "Whisper off: dictation runs here")
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(health: .success(Self.health(kokoro: false)))),
                       "read-aloud off: it runs here")
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(voices: .unauthorized(reason: "revoked_key"))),
                       "/health is open; a bad key only shows on /voices")
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(voices: .forbidden(reason: "missing_scope"))))
        XCTAssertTrue(ServerSpeechCheck.canServe(FakeStatusService(voices: .unavailable(message: nil))),
                      "503 comes after the key check")
        XCTAssertFalse(ServerSpeechCheck.canServe(FakeStatusService(sttAccess: .forbidden(reason: "missing_scope"))),
                       "issue #80: a tts-only key cannot dictate, so the server is not doing all the work")
    }

    func testTheFirstServerThatCanServeNamesTheLine() {
        let down = SpeechServer(id: "a", name: "Down", host: "100.64.0.1")
        let noAddress = SpeechServer(id: "b", name: "Unfinished")
        let up = SpeechServer(id: "c", name: "Laptop", host: "100.64.0.3")
        let upToo = SpeechServer(id: "d", name: "Later", host: "100.64.0.4")
        var asked: [String] = []
        let name = ServerSpeechCheck.firstServing([down, noAddress, up, upToo]) { server in
            asked.append(server.id)
            return server.id == "a" ? FakeStatusService(health: .failure(.unreachable)) : FakeStatusService()
        }
        XCTAssertEqual(name, "Laptop")
        XCTAssertEqual(asked, ["a", "c"], "in order, entries without an address skipped, stops at the first")
        XCTAssertNil(ServerSpeechCheck.firstServing([down]) { _ in nil }, "no key: not serving")
        XCTAssertNil(ServerSpeechCheck.firstServing([]) { _ in FakeStatusService() })
    }

    static func health(whisper: Bool = true, kokoro: Bool = true, piper: Bool = false) -> ServerHealth {
        ServerHealth(status: "ok", version: "1.0", whisper: whisper, kokoro: kokoro, piper: piper)
    }

    // MARK: - Model

    private final class Harness {
        var selected = true
        var serving = true
        var checks = 0
        var counts: ServerRoutingCounts
        var clock: Date
        let center = NotificationCenter()
        /// When set, the check waits for it (to race it against evidence).
        var gate: DispatchSemaphore?
        let lock = NSLock()

        init(now: Date) {
            clock = now
            counts = ServerRoutingCounts(since: now)
        }

        func model(interval: TimeInterval = 30) -> ServerSpeechStatusModel {
            ServerSpeechStatusModel(
                isSelected: { [unowned self] in self.selected },
                check: { [weak self] in
                guard let self else { return nil }
                    self.gate?.wait()
                    self.lock.lock(); defer { self.lock.unlock() }
                    self.checks += 1
                    return self.serving ? "Studio Linux" : nil
                },
                counts: { [unowned self] in self.counts },
                now: { [unowned self] in self.clock },
                checkInterval: interval,
                notifications: center)
        }

        var checkCount: Int { lock.lock(); defer { lock.unlock() }; return checks }
    }

    /// Runs the main run loop until `condition` holds (the check answers on main).
    private func spin(until condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func settle() {
        for _ in 0..<20 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testThisMacChosenShowsNoLineAndNeverChecks() {
        let harness = Harness(now: now)
        harness.selected = false
        let model = harness.model()
        model.refresh(localAvailable: true)
        settle()
        XCTAssertNil(model.line)
        XCTAssertFalse(model.showsBackupUse)
        XCTAssertEqual(harness.checkCount, 0, "nothing is sent to any server")
    }

    func testOpeningThePopoverChecksTheServerAndShowsWhatItFound() {
        let harness = Harness(now: now)
        let model = harness.model()
        model.refresh(localAvailable: true)
        XCTAssertNil(model.line, "the check runs off the main thread; nothing is guessed meanwhile")
        spin { model.line != nil }
        XCTAssertEqual(model.line, .server("Studio Linux"))
        XCTAssertTrue(model.showsBackupUse, "the servers are chosen: the count shows, even at 0")
        XCTAssertEqual(model.backupUse.count, 0)

        harness.serving = false
        harness.clock = now.addingTimeInterval(31)
        model.refresh(localAvailable: true)
        spin { model.line != .server("Studio Linux") }
        XCTAssertEqual(model.line, .thisMacBackup)

        harness.clock = now.addingTimeInterval(62)
        model.refresh(localAvailable: false)
        XCTAssertEqual(model.line, .offline, "no model here either")
    }

    func testReopeningSoonReusesTheLastCheck() {
        let harness = Harness(now: now)
        let model = harness.model(interval: 30)
        model.refresh(localAvailable: true)
        spin { model.line != nil }
        harness.clock = now.addingTimeInterval(10)
        model.refresh(localAvailable: true)
        settle()
        XCTAssertEqual(harness.checkCount, 1)
        harness.clock = now.addingTimeInterval(30)
        model.refresh(localAvailable: true)
        spin { harness.checkCount == 2 }
        XCTAssertEqual(harness.checkCount, 2)
        model.refresh(localAvailable: true, checkServer: false)
        settle()
        XCTAssertEqual(harness.checkCount, 2, "the Dashboard never checks")
    }

    func testRealRequestsMoveTheLine() {
        let harness = Harness(now: now)
        let model = harness.model()
        model.refresh(localAvailable: true)
        spin { model.line != nil }
        XCTAssertEqual(model.line, .server("Studio Linux"))

        harness.counts.routed += 1
        harness.counts.fallbacks += 1
        harness.counts.recent.append(event(5))
        harness.center.post(name: .serverRoutingCountsChanged, object: nil)
        settle()
        XCTAssertEqual(model.line, .thisMacBackup, "a dictation just fell back")
        XCTAssertEqual(model.backupUse.count, 1)

        harness.counts.routed += 1
        harness.counts.doneOnServer += 1
        harness.counts.lastServer = SpeechServerRef(id: "l", name: "Laptop")
        model.countsChanged()
        XCTAssertEqual(model.line, .server("Laptop"), "the next one was done on the laptop, and the line says so")
        XCTAssertEqual(model.backupUse.count, 1, "the fallback still counts this week")
    }

    func testARequestThatFellBackBeatsAnOlderCheckStillRunning() {
        let harness = Harness(now: now)
        harness.gate = DispatchSemaphore(value: 0)
        let model = harness.model()
        model.refresh(localAvailable: true)
        harness.counts.routed += 1
        harness.counts.fallbacks += 1
        harness.counts.recent.append(event(1))
        model.countsChanged()
        XCTAssertEqual(model.line, .thisMacBackup)
        harness.gate?.signal()
        spin { harness.checkCount == 1 }
        settle()
        XCTAssertEqual(model.line, .thisMacBackup, "the check started before the fallback; its answer is dropped")
    }

    func testSwitchingToThisMacHidesTheLineAndDropsALateCheck() {
        let harness = Harness(now: now)
        harness.gate = DispatchSemaphore(value: 0)
        let model = harness.model()
        model.refresh(localAvailable: true)
        harness.selected = false
        model.countsChanged()
        harness.gate?.signal()
        spin { harness.checkCount == 1 }
        settle()
        XCTAssertNil(model.line)
        XCTAssertFalse(model.showsBackupUse)

        harness.selected = true
        harness.gate = nil
        model.refresh(localAvailable: true)
        XCTAssertNil(model.line, "evidence from before the switch is not reused")
        spin { model.line != nil }
        XCTAssertEqual(model.line, .server("Studio Linux"))
    }

    func testRecentBackupUseStillShowsAfterSwitchingToThisMac() {
        let harness = Harness(now: now)
        harness.selected = false
        harness.counts.recent = [event(3600)]
        harness.counts.fallbacks = 1
        harness.counts.routed = 1
        let model = harness.model()
        model.refresh(localAvailable: true)
        XCTAssertTrue(model.showsBackupUse)
        XCTAssertEqual(model.backupUse.count, 1)
        XCTAssertNil(model.line)
    }

    func testTheRealFallbackLogDrivesTheModel() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("server-speech-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ServerFallbackLog(url: folder.appendingPathComponent(ServerFallbackLog.fileName),
                                now: { self.now }, notify: false)
        let model = ServerSpeechStatusModel(isSelected: { true }, check: { "Studio Linux" }, counts: { log.snapshot() },
                                        now: { self.now })
        model.refresh(localAvailable: true, checkServer: false)
        XCTAssertNil(model.line)
        log.recordFallback(event(2))
        model.countsChanged()
        XCTAssertEqual(model.line, .thisMacBackup)
        XCTAssertEqual(model.backupUse, ServerBackupUse(count: 1, atLeast: false))
        log.recordServer(SpeechServerRef(id: "s", name: "Studio Linux"), kind: .stt)
        model.countsChanged()
        XCTAssertEqual(model.line, .server("Studio Linux"))
        log.reset()
        model.countsChanged()
        XCTAssertEqual(model.backupUse, .none, "a reset starts the count again")
        XCTAssertEqual(model.line, .server("Studio Linux"), "a reset is no evidence about the servers")
    }

    // MARK: - Batched requests (review pass 1, finding 1)

    /// The real log with a model on it. Posting is off and `countsChanged()`
    /// is called once for the whole batch, as when two queued main-queue
    /// notifications are drained after both requests finished.
    private final class LogRig {
        let folder: URL
        let log: ServerFallbackLog
        var serving: Bool
        private let lock = NSLock()
        private var count = 0
        var model: ServerSpeechStatusModel!

        init(now: Date, serving: Bool) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("server-speech-status-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            log = ServerFallbackLog(url: folder.appendingPathComponent(ServerFallbackLog.fileName), now: { now }, notify: false)
            self.serving = serving
            model = ServerSpeechStatusModel(isSelected: { true }, check: { [weak self] in
                guard let self else { return nil }
                self.lock.lock(); defer { self.lock.unlock() }
                self.count += 1
                return self.serving ? "Studio Linux" : nil
            }, counts: { [weak self] in self?.log.snapshot() ?? ServerRoutingCounts(since: now) }, now: { now })
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        var checks: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    func testAFallbackThenAServerSuccessBeforeMainDrainsDoesNotClaimBackup() throws {
        for serverIsUp in [true, false] {
            let rig = try LogRig(now: now, serving: serverIsUp)
            let model = rig.model!
            model.refresh(localAvailable: true)          // popover opened: first check
            spin { model.line != nil }
            rig.log.recordFallback(event(2))             // fell back ...
            rig.log.recordServer(SpeechServerRef(id: "s", name: "Studio Linux"), kind: .tts)                 // ... then a speech server did one
            model.countsChanged()                        // one drain sees both
            XCTAssertNotEqual(model.line, .thisMacBackup,
                              "the order is unknown: the stale fallback is not asserted")
            XCTAssertNil(model.line, "unknown stays unknown until fresh evidence arrives")
            spin { model.line != nil }
            XCTAssertEqual(model.line, serverIsUp ? .server("Studio Linux") : .thisMacBackup, "a fresh check decides")
            XCTAssertEqual(rig.checks, 2)
            model.countsChanged()                        // the second queued notification: no change
            XCTAssertEqual(model.line, serverIsUp ? .server("Studio Linux") : .thisMacBackup)
        }
    }

    func testAServerSuccessThenAFallbackBeforeMainDrainsDoesNotClaimTheServer() throws {
        for serverIsUp in [true, false] {
            let rig = try LogRig(now: now, serving: serverIsUp)
            let model = rig.model!
            model.refresh(localAvailable: true)
            spin { model.line != nil }
            rig.log.recordServer(SpeechServerRef(id: "s", name: "Studio Linux"), kind: .stt)
            rig.log.recordFallback(event(2))
            model.countsChanged()
            XCTAssertNil(model.line, "the order is unknown: neither result is asserted")
            spin { model.line != nil }
            XCTAssertEqual(model.line, serverIsUp ? .server("Studio Linux") : .thisMacBackup, "a fresh check decides")
            XCTAssertEqual(rig.checks, 2)
        }
    }

    func testABatchedUpdateWithoutAPopoverSendsNothingToTheServer() throws {
        let rig = try LogRig(now: now, serving: true)
        let model = rig.model!
        model.refresh(localAvailable: true, checkServer: false)   // Dashboard only
        rig.log.recordFallback(event(2))
        rig.log.recordServer(SpeechServerRef(id: "s", name: "Studio Linux"), kind: .tts)
        model.countsChanged()
        settle()
        XCTAssertNil(model.line)
        XCTAssertEqual(rig.checks, 0, "the Dashboard alone never checks")
        XCTAssertEqual(model.backupUse.count, 1, "the fallback still counts")
        model.refresh(localAvailable: true)                   // the popover opens: checks now
        spin { model.line != nil }
        XCTAssertEqual(model.line, .server("Studio Linux"))
    }

    func testSequentialRequestsStillFollowTheLatestOne() throws {
        let rig = try LogRig(now: now, serving: true)
        let model = rig.model!
        model.refresh(localAvailable: true, checkServer: false)
        rig.log.recordFallback(event(3))
        model.countsChanged()
        XCTAssertEqual(model.line, .thisMacBackup)
        rig.log.recordServer(SpeechServerRef(id: "s", name: "Studio Linux"), kind: .stt)
        model.countsChanged()
        XCTAssertEqual(model.line, .server("Studio Linux"), "control: one update per request keeps the order")
        rig.log.recordFallback(event(1))
        model.countsChanged()
        XCTAssertEqual(model.line, .thisMacBackup)
    }

    // MARK: - Real settings changes (review pass 1, finding 2)

    /// A real `SpeechServerSettingsStore` on its own defaults suite, and a model that
    /// reads it the way the app's does. Nothing here calls `countsChanged()`
    /// or `refresh` after the first open: the store's save must reach the model.
    private final class SettingsRig {
        let suite = ThrowawayDefaults.newSuite("server-speech-status")
        let defaults: TestDefaults
        let center = NotificationCenter()
        let store: SpeechServerSettingsStore
        var model: ServerSpeechStatusModel!
        var gate: DispatchSemaphore?
        var checkAnswer = true
        /// Answers of the next checks, in order; `checkAnswer` once they are used up.
        var answers: [String?] = []
        private let lock = NSLock()
        private var count = 0

        /// `storage`: `.memory` (the default): these tests are about the
        /// model, not about persistence, and must not depend on the
        /// preferences daemon (`TestDefaults`, #16, #29).
        init(now: Date, storage: TestDefaults.Storage = .memory) {
            defaults = ThrowawayDefaults.open(suite) { TestDefaults(suite: $0, storage: storage) }
            store = SpeechServerSettingsStore(defaults: defaults, notifications: center)
            let store = store
            model = ServerSpeechStatusModel(
                isSelected: { store.load().location == .servers },
                check: { [weak self] in
                guard let self else { return nil }
                    self.gate?.wait()
                    self.lock.lock(); defer { self.lock.unlock() }
                    self.count += 1
                    if !self.answers.isEmpty { return self.answers.removeFirst() }
                    return self.checkAnswer ? "Studio Linux" : nil
                },
                counts: { ServerRoutingCounts(since: now) },
                servers: { store.load().servers },
                now: { now },
                settingsNotifications: center)
        }

        deinit { ThrowawayDefaults.remove(suite) }

        func save(_ location: SpeechEngineLocation) throws {
            try store.save(SpeechServerSettings(location: location,
                                                servers: [SpeechServer(id: "s", name: "Studio Linux", host: "100.64.0.7")]))
        }

        func save(servers: [SpeechServer]) throws {
            try store.save(SpeechServerSettings(location: .servers, servers: servers))
        }

        var checks: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    /// A rig in memory whose preferences are checked when the test ends:
    /// nothing it wrote went through the platform's preferences (#29).
    private func makeRig() -> SettingsRig {
        let rig = SettingsRig(now: now)
        addTeardownBlock { self.assertNothingReachedThePlatform(rig.defaults) }
        return rig
    }

    // MARK: - Server list changes with the servers still chosen (PR #85 review pass 1, finding 3)

    private let studio = SpeechServer(id: "s", name: "Studio Linux", host: "100.64.0.7")
    private let laptop = SpeechServer(id: "l", name: "Laptop", host: "100.64.0.8")

    /// A check for `initial` is blocked; `change` then happens while the servers
    /// stay chosen; the blocked check answers "Studio Linux" late. The late
    /// answer must not show, and a fresh check (which finds no server) decides.
    private func assertLateCheckIsDropped(initial: [SpeechServer], change: (SettingsRig) throws -> Void,
                                          file: StaticString = #filePath, line: UInt = #line) throws {
        let rig = makeRig()
        try rig.save(servers: initial)
        settle()                                      // the save's own notification, before the popover opens
        rig.checkAnswer = false                       // any check after the first finds nothing
        rig.answers = ["Studio Linux"]                // the first, blocked one finds the old server
        rig.gate = DispatchSemaphore(value: 0)
        rig.model.refresh(localAvailable: true)       // popover opens, check blocked
        spin(until: { rig.model.showsBackupUse })

        try change(rig)                               // real store write (or its notification) only
        for _ in 0..<3 { rig.gate?.signal() }         // the blocked check answers, then any fresh one
        spin(until: { rig.checks >= 2 })
        settle()
        XCTAssertGreaterThanOrEqual(rig.checks, 2, "the change starts a fresh check", file: file, line: line)
        XCTAssertNotEqual(rig.model.line, .server("Studio Linux"),
                          "the late answer belongs to a list that is gone", file: file, line: line)
        XCTAssertEqual(rig.model.line, .thisMacBackup, "the fresh check decided", file: file, line: line)
    }

    func testARemovedServersLateCheckIsDropped() throws {
        try assertLateCheckIsDropped(initial: [studio]) { try $0.save(servers: [laptop]) }
    }

    func testARenamedServersLateCheckIsDropped() throws {
        try assertLateCheckIsDropped(initial: [studio]) {
            try $0.save(servers: [SpeechServer(id: "s", name: "Renamed", host: "100.64.0.7")])
        }
    }

    func testAReaddressedServersLateCheckIsDropped() throws {
        try assertLateCheckIsDropped(initial: [studio]) {
            try $0.save(servers: [SpeechServer(id: "s", name: "Studio Linux", host: "100.64.0.99")])
        }
    }

    func testAReorderedListsLateCheckIsDropped() throws {
        try assertLateCheckIsDropped(initial: [studio, laptop]) { try $0.save(servers: [laptop, studio]) }
    }

    /// A new or forgotten token changes no saved value, only the notification
    /// the settings model posts (`SpeechServersModel`).
    func testATokenChangesLateCheckIsDropped() throws {
        try assertLateCheckIsDropped(initial: [studio]) {
            $0.center.post(name: .speechServersChanged, object: nil)
        }
    }

    func testAListChangeNobodyAnnouncedStillDropsTheLateCheck() throws {
        let rig = makeRig()
        try rig.save(servers: [studio])
        settle()
        rig.checkAnswer = false
        rig.answers = ["Studio Linux"]
        rig.gate = DispatchSemaphore(value: 0)
        rig.model.refresh(localAvailable: true)
        // Written without the store: no notification at all.
        let data = try JSONEncoder().encode([laptop])
        rig.defaults.set(data, forKey: SpeechServerSettingsStore.serversKey)
        for _ in 0..<3 { rig.gate?.signal() }
        spin(until: { rig.checks >= 2 })
        settle()
        XCTAssertNotEqual(rig.model.line, .server("Studio Linux"), "the list is read again before an answer is accepted")
        XCTAssertEqual(rig.model.line, .thisMacBackup)
    }

    func testUnrelatedPreferenceChangesKeepTheCheckAndItsAnswer() throws {
        let rig = makeRig()
        try rig.save(servers: [studio])
        settle()
        rig.model.refresh(localAvailable: true)
        spin { rig.model.line != nil }
        XCTAssertEqual(rig.model.line, .server("Studio Linux"))
        rig.center.post(name: UserDefaults.didChangeNotification, object: nil)   // some other preference
        settle()
        XCTAssertEqual(rig.model.line, .server("Studio Linux"), "same list: nothing is dropped")
        XCTAssertEqual(rig.checks, 1)
    }

    func testSavingThisMacWhileASuccessfulCheckIsBlockedDropsTheCheck() throws {
        try assertSavingThisMacDropsTheBlockedCheck()
    }

    /// #16: under load in CI the choice just saved sometimes read back as not
    /// the servers, because the preferences daemon didn't keep it. The test's
    /// preferences live only in memory, so a daemon that loses them can't
    /// change the result.
    func testSavingThisMacDropsTheBlockedCheckWhateverThePreferencesDaemonKeeps() throws {
        try assertSavingThisMacDropsTheBlockedCheck(daemonLosesTheSave: true)
    }

    /// `daemonLosesTheSave`: right after the first save, the platform's
    /// preferences for this suite (another object over the same name, not
    /// the rig's) lose the saved choice and list.
    private func assertSavingThisMacDropsTheBlockedCheck(daemonLosesTheSave: Bool = false) throws {
        let rig = makeRig()
        let platform = ThrowawayDefaults.open(rig.suite)
        try rig.save(.servers)
        if daemonLosesTheSave {
            platform.removeObject(forKey: SpeechServerSettingsStore.locationKey)
            platform.removeObject(forKey: SpeechServerSettingsStore.serversKey)
        }
        rig.gate = DispatchSemaphore(value: 0)
        rig.model.refresh(localAvailable: true)             // popover opens, check blocked
        XCTAssertTrue(rig.model.showsBackupUse)

        try rig.save(.thisMac)                              // real store write; nothing else called
        spin { !rig.model.showsBackupUse }
        XCTAssertFalse(rig.model.showsBackupUse, "This Mac chosen, nothing to show")
        rig.gate?.signal()                                  // the check now answers: serving
        spin { rig.checks == 1 }
        settle()
        XCTAssertNil(rig.model.line, "the late server answer belongs to a choice that is gone")
        XCTAssertFalse(rig.model.showsBackupUse)
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.locationKey),
                     "nothing of this test goes through the preferences daemon")
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.serversKey))
    }

    func testALateAnswerIsDroppedEvenIfNoNotificationAnnouncedTheChange() throws {
        let rig = makeRig()
        try rig.save(.servers)
        rig.gate = DispatchSemaphore(value: 0)
        rig.model.refresh(localAvailable: true)
        // Written without the store: no notification at all (Linux posts no
        // UserDefaults notification, and a writer may bypass the store).
        rig.defaults.set(SpeechEngineLocation.thisMac.rawValue, forKey: SpeechServerSettingsStore.locationKey)
        rig.gate?.signal()
        spin { rig.checks == 1 }
        settle()
        XCTAssertNil(rig.model.line, "the choice is read again before an answer is accepted")
        XCTAssertFalse(rig.model.showsBackupUse)
    }

    func testTheDashboardCountAppearsAndGoesWithTheSavedEngine() throws {
        let rig = makeRig()
        try rig.save(.thisMac)
        rig.model.refresh(localAvailable: true, checkServer: false)   // persistent Dashboard
        XCTAssertFalse(rig.model.showsBackupUse)

        try rig.save(.servers)                                       // Settings, no new request, no reopen
        spin { rig.model.showsBackupUse }
        XCTAssertTrue(rig.model.showsBackupUse, "the servers are chosen: the zero count shows")
        XCTAssertEqual(rig.model.backupUse.count, 0)
        XCTAssertNil(rig.model.line, "no evidence yet: no guess")
        XCTAssertEqual(rig.checks, 0, "the Dashboard sends nothing to any server")

        try rig.save(.thisMac)
        spin { !rig.model.showsBackupUse }
        XCTAssertFalse(rig.model.showsBackupUse)
    }

    func testSwitchingBackToTheServerAfterAnotherChoiceNeedsNewEvidence() throws {
        let rig = makeRig()
        try rig.save(.servers)
        rig.model.refresh(localAvailable: true)
        spin { rig.model.line != nil }
        XCTAssertEqual(rig.model.line, .server("Studio Linux"))

        try rig.save(.thisMac)
        spin { rig.model.line == nil }
        XCTAssertNil(rig.model.line)
        try rig.save(.servers)
        spin { rig.model.showsBackupUse }
        XCTAssertNil(rig.model.line, "the old answer is not reused")
    }
}

/// A server for the health check: each call answers as configured.
private final class FakeStatusService: SpeechServerService {
    private let healthAnswer: Result<ServerHealth, SpeechServerError>
    private let voicesError: SpeechServerError?

    private let sttAccessError: SpeechServerError?

    init(health: Result<ServerHealth, SpeechServerError> = .success(ServerSpeechStatusTests.health()),
         voices: SpeechServerError? = nil, sttAccess: SpeechServerError? = nil) {
        healthAnswer = health
        voicesError = voices
        sttAccessError = sttAccess
    }

    func checkTranscriptionAccess() throws {
        if let sttAccessError { throw sttAccessError }
    }

    func health() throws -> ServerHealth { try healthAnswer.get() }

    func voices(engine: String?) throws -> ServerVoiceList {
        if let voicesError { throw voicesError }
        return ServerVoiceList(engine: "kokoro", defaultVoice: "River", voices: [])
    }

    func transcribe(audioFile: URL, model: String?, language: String?,
                    budget: TimeInterval, isCancelled: (() -> Bool)?) throws -> ServerTranscript {
        throw SpeechServerError.unreachable
    }

    func synthesize(_ request: ServerSpeechRequest, budget: TimeInterval,
                    isCancelled: (() -> Bool)?) throws -> ServerSynthesizedAudio {
        throw SpeechServerError.unreachable
    }

    func job(id: String) throws -> ServerJob { throw SpeechServerError.unreachable }
}

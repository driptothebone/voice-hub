import XCTest
import VoiceHubControl
@testable import VoiceCore

/// Issue #116: an entry saved while its server was an older version (no
/// `id`, so unbound) binds by itself once the server is updated, with the
/// key it already has: on Settings' Check, on `voice-hub servers check`, and
/// on the router's minute tick without a wake or a network change. It then
/// knows the addresses the server reported and prefers the local network.
/// An older server, a refused key and an `id` that `/server/info` does not
/// confirm stay as they were; nothing binds from `/health` alone.
final class SpeechServerBindAfterUpdateTests: XCTestCase {
    static let serverX = "6f1c2a4e-0000-4000-8000-00000000000a"
    static let serverZ = "6f1c2a4e-0000-4000-8000-00000000000c"
    static let lan = "198.51.100.10"
    static let tailscale = "100.64.0.5"
    static let otherKey = "vhk_test0002_anotherSecretForTestsOnly012345678"

    var network: PathTestNetwork!
    private var apps: [PathTestApp] = []

    override func setUpWithError() throws {
        network = try PathTestNetwork()
    }

    override func tearDown() {
        apps.forEach { $0.settle() }
        apps.forEach { $0.close() }
        apps = []
        network.stop()
        super.tearDown()
    }

    // MARK: Fixtures

    /// As on the Mac mini in #116: saved with the server's Tailscale address
    /// only, while the server had no `id`; never bound.
    static func migrated() -> SpeechServer {
        SpeechServer(id: "entry-1", name: "", reportedName: "speech-box", host: tailscale)
    }

    /// Preferences only in memory (`TestDefaults`, #21): these tests are
    /// about binding, not about persistence, so a write the preferences
    /// daemon drops, or a flush it fails, on a loaded machine can't change
    /// their result. A scripted refusal (`refuseList`) still refuses.
    func app(keys: Bool = true) throws -> PathTestApp {
        let app = try PathTestApp(network: network, servers: [Self.migrated()], storage: .memory)
        if keys { try app.keys.saveKey(PathTestApp.key, server: "entry-1") }
        apps.append(app)
        return app
    }

    /// One server, answering on the local network and on Tailscale; no `id`
    /// yet (an older version) unless one is given.
    @discardableResult
    func hub(id: String? = nil) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: id, acceptedKey: PathTestApp.key)
        hub.reportedAddresses = [(Self.lan, "lan"), (Self.tailscale, "tailscale")]
        network.place(hub, at: Self.lan)
        network.place(hub, at: Self.tailscale)
        return hub
    }

    /// `voice-hub servers check` as the control commands run it, with the
    /// router's own path round (`paths`), as `SpeechServerCommands.live()`.
    func commands(_ app: PathTestApp) -> SpeechServerCommands {
        let network = network!
        return SpeechServerCommands(
            store: app.store, keyStore: app.keys, dial: { network.dial($0, $1, $2) },
            environment: { network.currentEnvironment }, paths: app.paths,
            makeService: { endpoint, key in
                network.dial(endpoint, key, SpeechServerPaths.dialLimits(ServerPath(host: endpoint.host, step: .tailscale)))
            })
    }

    /// Settings' pane over the same store, keys and router round, as
    /// `SpeechServersModel.init()` on the Mac.
    func model(_ app: PathTestApp) -> SpeechServersModel {
        let network = network!
        return SpeechServersModel(
            store: app.store, keyStore: app.keys,
            makeService: { endpoint, key in
                network.dial(endpoint, key, SpeechServerPaths.dialLimits(ServerPath(host: endpoint.host, step: .tailscale)))
            },
            dial: { network.dial($0, $1, $2) }, environment: { network.currentEnvironment }, paths: app.paths)
    }

    func check(_ app: PathTestApp) throws -> JSONValue {
        let commands = commands(app)
        return try offMain { try commands.check("entry-1") }
    }

    /// The paths' rounds run on their own queue; a bind's follow-up round
    /// starts right after the bind's round ends.
    func wait(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
              until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    var lanReady: ServerPathStatus { .ready(via: ServerPath(host: Self.lan, step: .localNetwork), misses: []) }

    func count(_ hub: FakeVoiceHub, _ request: String) -> Int { hub.log.filter { $0 == request }.count }

    func assertBoundWithTheSameKey(_ app: PathTestApp, file: StaticString = #filePath, line: UInt = #line) throws {
        let saved = try XCTUnwrap(app.saved, file: file, line: line)
        XCTAssertEqual(saved.id, "entry-1", "the same entry", file: file, line: line)
        XCTAssertEqual(saved.serverID, Self.serverX, file: file, line: line)
        XCTAssertEqual(saved.keyName, "my-macbook", file: file, line: line)
        XCTAssertEqual(saved.keyItem, Self.migrated().keyItem, "the same Keychain item: no new key", file: file, line: line)
        XCTAssertEqual(app.keys.keys, ["entry-1": PathTestApp.key], "no key changed or added", file: file, line: line)
        XCTAssertTrue(saved.addresses.contains(ServerAddressRecord(host: Self.lan, network: .lan, source: .server)),
                      "the local-network address the server reported is learned", file: file, line: line)
        XCTAssertTrue(saved.addresses.contains(ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .typed)),
                      "the saved address stays", file: file, line: line)
    }

    // MARK: Check

    func testCheckBindsAnEntryFromAnOlderServerOnceItIsUpdatedAndThenPrefersTheLocalNetwork() throws {
        let hub = try hub()
        let app = try app()
        let before = app.listBytes
        let older = try check(app)
        XCTAssertEqual(older["light"]?["state"], "ready")
        XCTAssertEqual(older["server"]?["bound"], false)
        XCTAssertEqual(hub.log, ["GET /health", "GET /voices", "POST /stt"], "an older server: #85's check, nothing else")
        XCTAssertEqual(app.listBytes, before)

        hub.id = Self.serverX // the server is updated
        let checked = try check(app)
        XCTAssertEqual(checked["light"]?["state"], "ready")
        XCTAssertEqual(checked["server"]?["bound"], true, "no longer \"older server (not bound)\"")
        XCTAssertEqual(checked["server"]?["server_id"], .string(Self.serverX))
        XCTAssertEqual(checked["server"]?["key_name"], "my-macbook")
        try assertBoundWithTheSameKey(app)
        XCTAssertTrue(hub.keyed.contains("GET /server/info"), "bound only after the authenticated /server/info")
        XCTAssertEqual(app.paths.status(for: "entry-1"), lanReady, "the router now uses the local network")
        XCTAssertEqual(app.saved?.lastPath.map(\.host), [Self.lan], "the local-network path is remembered for this network")

        let dialled = network.dialSnapshot().count
        XCTAssertNotNil(try app.transcribe().doneValue)
        XCTAssertEqual(Array(network.dialSnapshot()[dialled...]).filter(\.keyed).map(\.host), [Self.lan],
                       "speech goes over the local network, not Tailscale")
    }

    func testSettingsCheckBindsTheSameWay() throws {
        let hub = try hub()
        let app = try app()
        let model = model(app)
        model.recheck("entry-1")
        wait("the check ends") { !model.isChecking }
        XCTAssertNil(app.saved?.serverID, "an older server is not bound")
        XCTAssertEqual(model.rows.first?.light, .ready(ServerEngines(whisper: true, kokoro: true, piper: false)))

        hub.id = Self.serverX
        model.recheck("entry-1")
        wait("the check ends") { !model.isChecking }
        try assertBoundWithTheSameKey(app)
        wait("the pane shows the bound entry") { model.rows.first?.server.serverID == Self.serverX }
        XCTAssertEqual(model.rows.first?.light, .ready(ServerEngines(whisper: true, kokoro: true, piper: false)))
        XCTAssertEqual(app.paths.status(for: "entry-1"), lanReady)
    }

    func testCheckNeverBindsAnIDThatServerInfoDoesNotConfirm() throws {
        let hub = try hub(id: Self.serverX)
        hub.info = .other(Self.serverZ)
        let app = try app()
        let before = app.listBytes
        let checked = try check(app)
        XCTAssertTrue(hub.keyed.contains("GET /server/info"), "it was asked")
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before, "nothing written")
        XCTAssertEqual(checked["server"]?["bound"], false)
        XCTAssertEqual(checked["light"]?["state"], "ready", "its speech still goes to the saved address, as in #85")
    }

    func testCheckOfARefusedKeyStillShowsTheRefusalAndBindsNothing() throws {
        let hub = try hub(id: Self.serverX)
        hub.acceptedKey = Self.otherKey
        let app = try app()
        let before = app.listBytes
        let checked = try check(app)
        XCTAssertEqual(checked["light"]?["state"], "bad_key")
        XCTAssertEqual(checked["light"]?["problem"], "invalid")
        XCTAssertFalse(hub.log.contains("GET /server/info"))
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
    }

    // MARK: The router, without a wake or a network change

    func testTheMinuteTickBindsAnUpdatedServerAndThenUsesTheLocalNetwork() throws {
        let hub = try hub()
        let app = try app()
        XCTAssertNotNil(try app.transcribe().doneValue, "routed as in #85")
        app.settle()
        XCTAssertEqual(app.paths.status(for: "entry-1"), .olderServer(via: ServerPath(host: Self.tailscale, step: .tailscale)))
        XCTAssertNil(app.saved?.serverID)

        hub.id = Self.serverX // updated while this Mac stays on the same network
        app.paths.maintenance()
        wait("bound and on the local network") { app.saved?.serverID != nil && app.paths.status(for: "entry-1") == lanReady }
        app.settle()
        try assertBoundWithTheSameKey(app)
        let dialled = network.dialSnapshot().count
        XCTAssertNotNil(try app.transcribe().doneValue)
        XCTAssertEqual(Array(network.dialSnapshot()[dialled...]).filter(\.keyed).map(\.host), [Self.lan])
    }

    func testTheMinuteTickAsksAnOlderServerOnlyHealthAtMostOnceAMinute() throws {
        let hub = try hub()
        let app = try app()
        XCTAssertNotNil(try app.transcribe().doneValue)
        app.settle()
        let before = app.listBytes
        let keyed = hub.keyed
        let health = count(hub, "GET /health")
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /health"), health + 1, "one keyless /health")
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /health"), health + 1, "not again within the minute")
        app.clock.advance(60)
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /health"), health + 2)
        XCTAssertEqual(hub.keyed, keyed, "no key is sent to an older server by the tick")
        XCTAssertEqual(app.listBytes, before, "legacy mode (#85): nothing written")
        XCTAssertEqual(app.paths.status(for: "entry-1"), .olderServer(via: ServerPath(host: Self.tailscale, step: .tailscale)))
    }

    func testTheMinuteTickNeverBindsAnUnconfirmedIDAndDoesNotAskAgainOnThatNetwork() throws {
        let hub = try hub()
        let app = try app()
        XCTAssertNotNil(try app.transcribe().doneValue)
        app.settle()
        let before = app.listBytes
        hub.id = Self.serverX
        hub.info = .other(Self.serverZ)
        app.paths.maintenance()
        app.settle()
        XCTAssertTrue(hub.keyed.contains("GET /server/info"), "the binding round ran once")
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
        let requests = hub.log.count
        for _ in 0..<3 {
            app.clock.advance(60)
            app.paths.maintenance()
            app.settle()
        }
        XCTAssertEqual(hub.log.count, requests, "a final answer (id not confirmed) is not asked again on this network")
        XCTAssertNotNil(try app.transcribe().doneValue, "still routed as in #85")
    }

    func testTheMinuteTickLeavesARefusedKeyRefusedAndDoesNotAskAgain() throws {
        let hub = try hub()
        let app = try app()
        XCTAssertNotNil(try app.transcribe().doneValue)
        app.settle()
        let before = app.listBytes
        hub.id = Self.serverX
        hub.acceptedKey = Self.otherKey
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(app.paths.status(for: "entry-1"),
                       .keyRefused(at: ServerPath(host: Self.tailscale, step: .tailscale), authReason: "invalid_key", bound: false))
        XCTAssertFalse(hub.log.contains("GET /server/info"))
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
        let requests = hub.log.count
        app.clock.advance(60)
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(hub.log.count, requests, "not asked again on this network")
    }

    func testTheMinuteTickBindsNothingFromHealthAlone() throws {
        let hub = try hub(id: Self.serverX)
        let app = try app(keys: false)
        let before = app.listBytes
        _ = try app.transcribe()
        app.settle()
        for _ in 0..<2 {
            app.clock.advance(60)
            app.paths.maintenance()
            app.settle()
        }
        XCTAssertEqual(hub.keyed, [], "no key exists, none is sent")
        XCTAssertTrue(hub.log.allSatisfy { $0 == "GET /health" })
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
    }

    // MARK: A round that got no final answer is asked again (review pass 1)

    /// The entry from an older server, used once on this network: routed
    /// as in #85, with one round next to it that found an older server.
    func usedOlderServer(file: StaticString = #filePath, line: UInt = #line) throws -> (FakeVoiceHub, PathTestApp) {
        let hub = try hub()
        let app = try app()
        XCTAssertNotNil(try app.transcribe().doneValue, file: file, line: line)
        app.settle()
        XCTAssertEqual(app.paths.status(for: "entry-1"), .olderServer(via: ServerPath(host: Self.tailscale, step: .tailscale)),
                       file: file, line: line)
        return (hub, app)
    }

    /// One minute later, the tick; then the bound entry's own round.
    func nextMinuteBinds(_ app: PathTestApp, file: StaticString = #filePath, line: UInt = #line) {
        app.clock.advance(60)
        app.paths.maintenance()
        wait("bound and on the local network", file: file, line: line) {
            app.saved?.serverID != nil && app.paths.status(for: "entry-1") == lanReady
        }
        app.settle()
    }

    func testAServerInfoThatTimesOutIsAskedAgainTheNextMinuteAndBinds() throws {
        let (hub, app) = try usedOlderServer()
        hub.id = Self.serverX // updated; its first /server/info times out
        hub.info = .hang
        app.paths.maintenance()
        app.settle(20)
        XCTAssertEqual(count(hub, "GET /server/info"), 1, "the binding round asked")
        XCTAssertNil(app.saved?.serverID, "no answer: nothing bound")
        hub.info = .same
        let requests = hub.log.count
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(hub.log.count, requests, "not again within the minute")
        nextMinuteBinds(app)
        try assertBoundWithTheSameKey(app)
        XCTAssertEqual(app.saved?.lastPath.map(\.host), [Self.lan])
    }

    func testAKeyProbeWithNoAnswerIsAskedAgainTheNextMinuteAndBinds() throws {
        let (hub, app) = try usedOlderServer()
        hub.id = Self.serverX
        hub.dropsKeyProbe = true
        app.paths.maintenance()
        app.settle()
        XCTAssertTrue(hub.keyed.contains("GET /voices"), "the key probe was sent")
        XCTAssertFalse(hub.log.contains("GET /server/info"))
        XCTAssertNil(app.saved?.serverID)
        hub.dropsKeyProbe = false
        nextMinuteBinds(app)
        try assertBoundWithTheSameKey(app)
    }

    func testABindingThatCouldNotBeSavedIsTriedAgainTheNextMinute() throws {
        let (hub, app) = try usedOlderServer()
        let before = app.listBytes
        let writes = app.defaults.listWrites
        hub.id = Self.serverX
        app.defaults.refuseList = true // the preferences refuse the binding's write once
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /server/info"), 1, "confirmed by /server/info")
        XCTAssertGreaterThan(app.defaults.listWrites, writes, "the binding's commit was tried")
        XCTAssertNil(app.saved?.serverID, "the commit did not take")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertEqual(app.paths.bindingProblem(for: "entry-1"), .unbound)
        app.defaults.refuseList = false
        let requests = hub.log.count
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(hub.log.count, requests, "not again within the minute")
        nextMinuteBinds(app)
        try assertBoundWithTheSameKey(app)
        XCTAssertNil(app.paths.bindingProblem(for: "entry-1"))
    }

    func testAfterAFailedServerInfoANewHealthIDIsSeenTheNextMinuteAndBoundWhenConfirmed() throws {
        try assertANewHealthIDIsBoundTheNextMinute()
    }

    /// #21: under load in CI the binding was not there within the wait,
    /// as when the preferences daemon doesn't keep the list the bind just
    /// wrote (its read-back fails, the commit is undone, and the next try is
    /// a minute away). The test's preferences live only in memory, so a
    /// daemon that loses that list can't change the result.
    func testANewHealthIDIsBoundTheNextMinuteWhateverThePreferencesDaemonKeeps() throws {
        try assertANewHealthIDIsBoundTheNextMinute(daemonLosesTheBinding: true)
    }

    /// `daemonLosesTheBinding`: right after the next minute's round writes
    /// the binding, the platform's preferences for this suite (another
    /// object over the same name, not the app's) lose the list again, before
    /// the write is read back and checked.
    private func assertANewHealthIDIsBoundTheNextMinute(daemonLosesTheBinding: Bool = false) throws {
        let (hub, app) = try usedOlderServer()
        let platform = ThrowawayDefaults.open(app.suite)
        let drop = DropOnce()
        app.defaults.onListRead = { [weak defaults = app.defaults] in
            guard let defaults, drop.fires(listWrites: defaults.listWrites) else { return }
            platform.removeObject(forKey: SpeechServerSettingsStore.serversKey)
        }
        hub.id = Self.serverX
        hub.info = .unavailable // the server is restarting: 503
        app.paths.maintenance()
        app.settle()
        XCTAssertNil(app.saved?.serverID)
        hub.id = Self.serverZ // the server now reports another id, and /server/info confirms it
        hub.info = .same
        if daemonLosesTheBinding { drop.arm(afterListWrites: app.defaults.listWrites) }
        nextMinuteBinds(app)
        XCTAssertEqual(app.saved?.serverID, Self.serverZ, "the id /health and /server/info both name now")
        XCTAssertEqual(app.keys.keys, ["entry-1": PathTestApp.key], "no key changed or added")
        XCTAssertEqual(drop.fired, daemonLosesTheBinding, "the binding's write was read back")
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.serversKey),
                     "nothing of this test goes through the preferences daemon")
    }

    func testAfterAFailedServerInfoANewHealthIDThatIsNotConfirmedBindsNothing() throws {
        let (hub, app) = try usedOlderServer()
        let before = app.listBytes
        hub.id = Self.serverX
        hub.info = .unavailable // the server is restarting: 503
        app.paths.maintenance()
        app.settle()
        hub.id = Self.serverZ // /health names another id; /server/info still names the first
        hub.info = .other(Self.serverX)
        app.clock.advance(60)
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /server/info"), 2, "the next minute's round saw the new id and asked")
        XCTAssertNil(app.saved?.serverID, "not confirmed: nothing bound")
        XCTAssertEqual(app.listBytes, before, "nothing written")
        let requests = hub.log.count
        for _ in 0..<2 {
            app.clock.advance(60)
            app.paths.maintenance()
            app.settle()
        }
        XCTAssertEqual(hub.log.count, requests, "a final answer: not asked again on this network")
        XCTAssertNotNil(try app.transcribe().doneValue, "still routed as in #85")
    }

    /// A round with no final answer is asked again only once the minute is up:
    /// the tick never turns into a loop.
    func testAfterAFailedServerInfoTheTickWaitsAMinute() throws {
        let (hub, app) = try usedOlderServer()
        hub.id = Self.serverX
        hub.info = .unavailable // the server is restarting: 503
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /server/info"), 1)
        let dials = network.dialSnapshot().count
        for _ in 0..<3 {
            app.paths.maintenance()
            app.settle()
        }
        app.clock.advance(30)
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(network.dialSnapshot().count, dials, "no request before the minute is up")
        app.clock.advance(30)
        app.paths.maintenance()
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /server/info"), 2, "one round a minute later, not two")
        XCTAssertNil(app.saved?.serverID)
    }

    // MARK: A final answer is not asked again on this network

    /// The next network change (or a wake) asks again; the tick does not.
    func assertAsksAgainOnlyAfterANetworkChange(_ hub: FakeVoiceHub, _ app: PathTestApp, asked request: String,
                                                file: StaticString = #filePath, line: UInt = #line) {
        let requests = hub.log.count
        let asked = count(hub, request)
        for _ in 0..<2 {
            app.clock.advance(60)
            app.paths.maintenance()
            app.settle()
        }
        XCTAssertEqual(hub.log.count, requests, "not asked again on this network", file: file, line: line)
        app.paths.networkChanged()
        app.settle()
        XCTAssertEqual(count(hub, request), asked + 1, "asked again after a network change", file: file, line: line)
    }

    func testARefusedKeyIsAskedAgainOnlyAfterANetworkChange() throws {
        let (hub, app) = try usedOlderServer()
        hub.id = Self.serverX
        hub.acceptedKey = Self.otherKey
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(app.paths.status(for: "entry-1"),
                       .keyRefused(at: ServerPath(host: Self.tailscale, step: .tailscale), authReason: "invalid_key", bound: false))
        assertAsksAgainOnlyAfterANetworkChange(hub, app, asked: "GET /voices")
        XCTAssertFalse(hub.log.contains("GET /server/info"))
        XCTAssertNil(app.saved?.serverID)
    }

    func testAnUnconfirmedIDIsAskedAgainOnlyAfterANetworkChange() throws {
        let (hub, app) = try usedOlderServer()
        let before = app.listBytes
        hub.id = Self.serverX
        hub.info = .other(Self.serverZ)
        app.paths.maintenance()
        app.settle()
        assertAsksAgainOnlyAfterANetworkChange(hub, app, asked: "GET /server/info")
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
    }

    func testAServerInfoFromAnOlderServerIsAskedAgainOnlyAfterANetworkChange() throws {
        let (hub, app) = try usedOlderServer()
        let before = app.listBytes
        hub.id = Self.serverX
        hub.info = .notFound
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(app.paths.status(for: "entry-1"), .olderServer(via: ServerPath(host: Self.tailscale, step: .tailscale)))
        assertAsksAgainOnlyAfterANetworkChange(hub, app, asked: "GET /server/info")
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.listBytes, before)
    }

    func testAnotherEntrysServerIsAskedAgainOnlyAfterANetworkChange() throws {
        let hub = try hub()
        // Another entry is bound to the same server already (at an address no hub answers on).
        let twin = SpeechServer(id: "twin", name: "", reportedName: "speech-box", addresses: [
            ServerAddressRecord(host: "198.51.100.20", network: .lan, source: .server),
        ], serverID: Self.serverX, keyName: "my-macbook")
        let app = try PathTestApp(network: network, servers: [Self.migrated(), twin], storage: .memory)
        apps.append(app)
        try app.keys.saveKey(PathTestApp.key, server: "entry-1")
        XCTAssertNotNil(try app.transcribe().doneValue)
        app.settle()
        let before = app.listBytes
        hub.id = Self.serverX
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /server/info"), 1)
        XCTAssertEqual(app.paths.bindingProblem(for: "entry-1"), .sameServer(entryID: "twin"))
        assertAsksAgainOnlyAfterANetworkChange(hub, app, asked: "GET /server/info")
        XCTAssertNil(app.store.load().server(id: "entry-1")?.serverID)
        XCTAssertEqual(app.listBytes, before, "nothing bound")
    }

    /// A new key for a refused entry is asked the next minute (memory
    /// only: the settled answer was about the key it replaced).
    func testANewKeyForARefusedEntryIsTriedTheNextMinute() throws {
        let (hub, app) = try usedOlderServer()
        hub.id = Self.serverX
        hub.acceptedKey = Self.otherKey
        app.paths.maintenance()
        app.settle()
        app.clock.advance(60)
        app.paths.maintenance()
        app.settle()
        XCTAssertEqual(count(hub, "GET /voices"), 1, "refused once by the tick, not asked again")
        let store = app.store, keys = app.keys
        let saved = offMain {
            SpeechServerWriter.owner(of: store).perform(keys: keys) { SpeechServerEdits().replaceKey("entry-1", with: Self.otherKey, in: $0) }
        }
        guard case .saved(let replaced, _) = saved else { return XCTFail("the new key was not saved: \(saved)") }
        XCTAssertNotEqual(replaced.keyItem, Self.migrated().keyItem, "a new Keychain item")
        nextMinuteBinds(app)
        XCTAssertEqual(app.saved?.serverID, Self.serverX)
        XCTAssertEqual(app.saved?.keyItem, replaced.keyItem, "bound with the new key")
    }

    // MARK: Wiring

    /// The Mac's pane and command check with the router's own round, so what
    /// a Check binds and finds is what speech uses next.
    func testThePaneAndTheCommandCheckWithTheRoutersOwnRound() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        let model = try String(contentsOf: sources.appendingPathComponent("SpeechServersModel.swift"), encoding: .utf8)
        let commands = try String(contentsOf: sources.appendingPathComponent("SpeechServerCommands.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("paths: SpeechServerRouter.shared.paths)"), "SpeechServersModel.init()")
        XCTAssertTrue(commands.contains("paths: SpeechServerRouter.shared.paths,"), "SpeechServerCommands.live()")
    }
}

private extension ServerAttempt {
    var doneValue: Value? {
        if case .done(let value) = self { return value }
        return nil
    }
}

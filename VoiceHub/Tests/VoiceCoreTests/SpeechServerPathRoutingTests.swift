import XCTest
@testable import VoiceCore

/// The router with path rules (issue #80 PR 3, design §6 item 3), end to end:
/// the real `SpeechServerClient`, fake Voice Hubs on loopback behind
/// documentation addresses, a real settings store and in-memory keys.
final class SpeechServerPathRoutingTests: XCTestCase {
    static let serverX = "6f1c2a4e-0000-4000-8000-00000000000a"
    static let serverY = "6f1c2a4e-0000-4000-8000-00000000000b"
    static let serverZ = "6f1c2a4e-0000-4000-8000-00000000000c"
    static let lan = "198.51.100.10"
    static let lan2 = "198.51.100.11"
    static let tailscale = "100.64.0.5"
    static let networkA = "en0|198.51.100.0/24"
    static let networkB = "en0|192.0.2.0/24"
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

    func app(_ servers: [SpeechServer], keys: Bool = true, withPaths: Bool = true) throws -> PathTestApp {
        let app = try PathTestApp(network: network, servers: servers, withPaths: withPaths)
        if keys { for server in servers { try app.keys.saveKey(PathTestApp.key, server: server.id) } }
        apps.append(app)
        return app
    }

    @discardableResult
    func hub(_ host: String, id: String? = serverX, key: String? = PathTestApp.key) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: id, acceptedKey: key)
        hub.reportedAddresses = [(Self.lan, "lan"), (Self.tailscale, "tailscale")]
        network.place(hub, at: host)
        return hub
    }

    /// A bound entry: its server reported a LAN and a Tailscale address.
    static func bound(id: String = "entry-1", serverID: String = serverX) -> SpeechServer {
        SpeechServer(id: id, name: "", reportedName: "speech-box", addresses: [
            ServerAddressRecord(host: lan, network: .lan, source: .server),
            ServerAddressRecord(host: tailscale, network: .tailscale, source: .server),
        ], serverID: serverID, keyName: "my-macbook")
    }

    /// A migrated entry (#85's list): one typed address, unbound.
    static func migrated(id: String = "entry-1", host: String = lan) -> SpeechServer {
        SpeechServer(id: id, name: "", reportedName: "speech-box", host: host)
    }

    func done<Value>(_ attempt: ServerAttempt<Value>, file: StaticString = #filePath, line: UInt = #line) -> Value? {
        guard case .done(let value) = attempt else { XCTFail("expected a server result, got \(attempt)", file: file, line: line); return nil }
        return value
    }

    func fellBack<Value>(_ attempt: ServerAttempt<Value>, file: StaticString = #filePath, line: UInt = #line) -> ServerFallbackEvent? {
        guard case .useThisMac(let event?) = attempt else {
            XCTFail("expected a counted fallback, got \(attempt)", file: file, line: line)
            return nil
        }
        return event
    }

    private func via(_ host: String, _ step: ServerPathStep) -> ServerPath { ServerPath(host: host, step: step) }

    // MARK: The fixture's own check

    /// #34: an app closed before `tearDown` is checked as it closes. Here the
    /// platform's preferences get the list the app wrote, as if it had gone
    /// back to them: closing it early reports that key.
    func testAnAppClosedEarlyReportsAWriteThatReachedThePlatform() throws {
        let app = try app([Self.bound()])
        XCTAssertEqual(app.defaults.keysOnThePlatform, [], "the app wrote only to memory")
        var reported: [String] = []
        app.defaults.reportPlatformWrite = { reported.append($0) }
        ThrowawayDefaults.open(app.suite).set(try XCTUnwrap(app.listBytes), forKey: SpeechServerSettingsStore.serversKey)
        app.close()
        XCTAssertEqual(reported, [SpeechServerSettingsStore.serversKey])
        XCTAssertTrue(ThrowawayDefaults.isRemoved(app.suite))
    }

    // MARK: The design's cases

    func testLANDownTailscaleUpIsReadyViaTailscaleWithNoErrorAndAGreyNote() throws {
        try hub(Self.lan).up = false
        try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.text, "hello from the server")
        XCTAssertEqual(transcript?.server?.id, "entry-1")
        let status = app.paths.status(for: "entry-1")
        guard case .ready(let via, _) = status else { return XCTFail("\(status)") }
        XCTAssertEqual(via, self.via(Self.tailscale, .tailscale))
        XCTAssertEqual(app.paths.note(for: "entry-1"), "Local network: no answer, using Tailscale")
        XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true))
        XCTAssertEqual(app.log.snapshot().fallbacks, 0, "no error, no fallback")
        XCTAssertEqual(app.router.state(), .ready)
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkA, host: Self.tailscale)],
                       "remembered for this network")
    }

    func testLANUpTailscaleIsNeverDialled() throws {
        try hub(Self.lan)
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        XCTAssertNotNil(done(try app.transcribe()))
        XCTAssertNotNil(done(try app.transcribe()))
        app.settle()
        XCTAssertEqual(tailscale.requests.count, 0)
        XCTAssertFalse(network.dialledHosts().contains(Self.tailscale))
        XCTAssertNil(app.paths.note(for: "entry-1"))
    }

    func testAllDownIsOneErrorListingEveryPath() throws {
        try hub(Self.lan).up = false
        try hub(Self.tailscale).up = false
        let app = try app([Self.bound()])
        let event = fellBack(try app.transcribe())
        XCTAssertEqual(event?.reason, "unreachable")
        XCTAssertEqual(app.log.snapshot().fallbacks, 1, "one fallback, one error")
        guard case .coolingDown = app.router.state() else { return XCTFail("every path failed: the cool-down starts") }
        let status = app.paths.status(for: "entry-1")
        XCTAssertEqual(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true),
                       "Can't reach speech-box. Tried, in order: Local network 198.51.100.10: No answer (1 s); "
                       + "Tailscale 100.64.0.5: No answer (3 s)")
    }

    func testNetworkClosedShowsItsFixLine() throws {
        try hub(Self.lan).closedNetwork = "lan"
        try hub(Self.tailscale).up = false
        let app = try app([Self.bound()])
        _ = fellBack(try app.transcribe())
        let status = app.paths.status(for: "entry-1")
        guard case .cantReach(let misses) = status else { return XCTFail("\(status)") }
        XCTAssertEqual(misses.first?.reason, .networkClosed(network: .lan, why: "switch_off"))
        let lines = ServerPathRules.pathLines(misses, server: "speech-box", platform: "linux", bound: true)
        XCTAssertEqual(lines.first, "Local network 198.51.100.10: Local network sharing is off on speech-box. "
                       + "On speech-box run: voice-hub --yes network lan on")
        // #89 part 3 in today's Settings light: the probe shows the closed network and its fix.
        let probe = ServerProbe.run(network.dial(ServerEndpoint(host: Self.lan, port: 8788)!, PathTestApp.key, .standard))
        XCTAssertEqual(probe.light, .offline(.networkClosed(network: "lan")))
        XCTAssertEqual(probe.light.detailKey,
                       "Local network sharing is off on this server. On the server run: voice-hub --yes network lan on")
        XCTAssertTrue(probe.light.detailIsWarning)
    }

    func testKeyRefusedStopsABoundRound() throws {
        let lan = try hub(Self.lan, key: nil)
        lan.refusal = "revoked_key"
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let event = fellBack(try app.transcribe())
        XCTAssertEqual(event?.reason, "unauthorized")
        XCTAssertEqual(tailscale.requests.count, 0, "the other paths reach the same key list: not asked")
        XCTAssertEqual(app.router.state(), .ready, "a refused key is not a cool-down")
        XCTAssertEqual(app.paths.status(for: "entry-1"),
                       .keyRefused(at: via(Self.lan, .localNetwork), authReason: "revoked_key", bound: true))
        XCTAssertEqual(app.saved?.serverID, Self.serverX, "a refused key never touches the binding")
    }

    func testTailscaleOffHereIsSkipped() throws {
        try hub(Self.lan).up = false
        let tailscale = try hub(Self.tailscale)
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: false))
        let app = try app([Self.bound()])
        _ = fellBack(try app.transcribe())
        XCTAssertEqual(tailscale.requests.count, 0, "never dialled")
        let status = app.paths.status(for: "entry-1")
        XCTAssertTrue(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true)?
            .contains("Tailscale 100.64.0.5: Tailscale is off on this Mac") == true)
    }

    func testANetworkChangeStartsANewRoundAndTheCountersKeepTheSameID() throws {
        let lan = try hub(Self.lan)
        try hub(Self.tailscale)
        let app = try app([Self.bound()])
        XCTAssertNotNil(done(try app.transcribe()))
        guard case .ready(let first, _) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(first.step, .localNetwork)
        // Another network, where the LAN address leads nowhere.
        lan.up = false
        network.setEnvironment(.init(fingerprint: Self.networkB, hasTailscale: true))
        app.paths.networkChanged()
        app.settle()
        guard case .ready(let second, _) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(second.step, .tailscale, "the new round found Tailscale")
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.server?.id, "entry-1")
        let counts = app.log.snapshot()
        XCTAssertEqual(counts.doneOnServer, 2)
        XCTAssertEqual(counts.lastServer?.id, "entry-1", "keyed by id, not by address")
        XCTAssertEqual(counts.fallbacks, 0)
        XCTAssertEqual(app.saved?.lastPath, [ServerNetworkPath(fingerprint: Self.networkB, host: Self.tailscale),
                                             ServerNetworkPath(fingerprint: Self.networkA, host: Self.lan)])
        // Back on the first network: its last path is used at once.
        lan.up = true
        network.setEnvironment(.init(fingerprint: Self.networkA, hasTailscale: true))
        app.paths.networkChanged()
        XCTAssertNotNil(done(try app.transcribe()))
        app.settle()
    }

    func testASixtyRoundLANFlapNeverShowsAnError() throws {
        let lan = try hub(Self.lan)
        try hub(Self.tailscale)
        let app = try app([Self.bound()])
        let entry = try XCTUnwrap(app.saved)
        for round in 0..<60 {
            lan.up = round.isMultiple(of: 2)
            app.paths.checkOffMain(try XCTUnwrap(app.store.load().server(id: entry.id)))
            let status = app.paths.status(for: entry.id)
            XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true), "round \(round)")
            guard case .ready = status else { return XCTFail("round \(round): \(status)") }
            if round.isMultiple(of: 10) { XCTAssertNotNil(done(try app.transcribe()), "round \(round)") }
        }
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
    }

    func testAConnectFailureMovesTheRequestToTheNextPathOfTheSameServer() throws {
        let lan = try hub(Self.lan)
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        XCTAssertNotNil(done(try app.transcribe()))
        // The LAN path in use goes away between requests (refused: nothing sent).
        lan.up = false
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.server?.id, "entry-1", "same server, next path")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /stt" }.count, 1)
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
        XCTAssertEqual(app.router.state(), .ready, "one path failed, not every path: no cool-down")
        // The server's LAN switch goes off while LAN is in use: `403 network_closed`
        // comes before it reads anything, so the request moves to Tailscale too.
        lan.up = true
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        guard case .ready(let back, _) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(back.step, .localNetwork)
        lan.closedNetwork = "lan"
        XCTAssertEqual(done(try app.transcribe())?.server?.id, "entry-1")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /stt" }.count, 2)
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
    }

    func testAFailureAfterTheAudioWasSentGoesToTheNextServerNotTheNextPath() throws {
        let lan = try hub(Self.lan)
        let tailscale = try hub(Self.tailscale)
        let app = try app([Self.bound()])
        XCTAssertNotNil(done(try app.transcribe()))
        // Closed after the audio arrived, and silent after the audio arrived (a timeout).
        lan.dropsSpeech = true
        let dropped = fellBack(try app.transcribe())
        XCTAssertEqual(dropped?.serverTried, true)
        lan.dropsSpeech = false
        app.clock.advance(31)
        lan.hangsSpeech = true
        let silent = fellBack(try app.transcribe())
        XCTAssertEqual(silent?.reason, "timeout")
        XCTAssertEqual(lan.log.filter { $0 == "POST /stt" }.count, 3, "the audio reached the LAN path each time")
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /stt" }.count, 0, "the audio is never sent twice to one server")
        // The same for read-aloud, whose text goes in a request body rather than an upload.
        app.clock.advance(31)
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(fellBack(app.synthesize())?.reason, "timeout")
        XCTAssertEqual(lan.log.filter { $0 == "POST /tts" }.count, 1)
        XCTAssertEqual(tailscale.log.filter { $0 == "POST /tts" }.count, 0, "the text is never sent twice to one server")
        lan.stop()
    }

    func testAServerWithNoModelOfAKindIsSkippedForThatKindOnly() throws {
        let noSTT = try hub(Self.lan)
        noSTT.models = #"{"stt":[],"tts":{"kokoro":54,"piper":0}}"#
        let older = try hub(Self.lan2, id: nil)
        let app = try app([Self.bound(), Self.migrated(id: "entry-2", host: Self.lan2)])
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.paths.offers(for: "entry-1")?.speechToText, false)
        let transcript = done(try app.transcribe())
        XCTAssertEqual(transcript?.server?.id, "entry-2", "the next server does speech-to-text")
        XCTAssertFalse(noSTT.log.contains("POST /stt"), "not asked for a kind it has no model of")
        XCTAssertEqual(app.log.snapshot().fallbacks, 0)
        XCTAssertNotNil(done(app.synthesize()), "still used for read-aloud")
        XCTAssertTrue(noSTT.log.contains("POST /tts"))
        // An entry with no `/server/info` (older server) is asked, and falls through on failure.
        older.up = false
        XCTAssertEqual(fellBack(try app.transcribe())?.reason, "unreachable")
        XCTAssertTrue(network.dialledHosts().contains(Self.lan2))
        // Only servers that said they offer nothing were left: not asked, counted as such.
        let noModelOnly = try self.app([Self.bound(id: "entry-3")])
        noModelOnly.paths.checkOffMain(try XCTUnwrap(noModelOnly.saved))
        let skipped = fellBack(try noModelOnly.transcribe())
        XCTAssertEqual(skipped?.reason, SpeechServerRouter.noModelReason)
        XCTAssertEqual(skipped?.serverTried, false)
    }

    // MARK: Older servers

    func testOlderServerConnectSavesOneTypedAddressUnboundAfterHealthVoicesAndEmptySTT() throws {
        let older = try hub(Self.lan, id: nil)
        let app = try app([])
        XCTAssertEqual(app.connect.add(host: Self.lan, port: 8788, key: PathTestApp.key), .added(id: "added-1", bound: false))
        XCTAssertEqual(older.log, ["GET /health", "GET /voices", "POST /stt"], "/server/info is not asked")
        let saved = try XCTUnwrap(app.saved)
        XCTAssertNil(saved.serverID)
        XCTAssertNil(saved.keyName)
        XCTAssertEqual(saved.addresses, [ServerAddressRecord(host: Self.lan, network: .lan, source: .typed)])
        XCTAssertEqual(app.keys.keys, ["added-1": PathTestApp.key])
        let entry = try XCTUnwrap((try JSONSerialization.jsonObject(with: XCTUnwrap(app.listBytes)) as? [[String: Any]])?.first)
        XCTAssertEqual(Set(entry.keys), ["id", "name", "host", "port"], "written exactly as #85 wrote it")
        // With an `id` but a `/server/info` that is 404 or unreadable: still older, nothing used from it.
        for answer in [FakeVoiceHub.Info.notFound, .garbage] {
            let hub = try self.hub(Self.lan2)
            hub.info = answer
            let other = try self.app([])
            XCTAssertEqual(other.connect.add(host: Self.lan2, port: 8788, key: PathTestApp.key),
                           .added(id: "added-1", bound: false), "\(answer)")
            XCTAssertEqual(hub.log, ["GET /health", "GET /voices", "POST /stt", "GET /server/info"])
            XCTAssertEqual(other.saved?.addresses, [ServerAddressRecord(host: Self.lan2, network: .lan, source: .typed)])
            XCTAssertNil(other.saved?.serverID)
        }
    }

    func testOlderServerMigratedRoutingIsByteIdenticalToTheOneAddressRouter() throws {
        func run(withPaths: Bool) throws -> (requests: [String], counts: ServerRoutingCounts, states: [ServerRouteState],
                                              list: Data?, hub: FakeVoiceHub, app: PathTestApp) {
            let hub = try self.hub(Self.lan, id: nil)
            let app = try self.app([Self.migrated()], withPaths: withPaths)
            let listBefore = app.listBytes
            var states: [ServerRouteState] = []
            XCTAssertNotNil(done(try app.transcribe()))
            states.append(app.router.state())
            app.settle()
            hub.up = false
            _ = fellBack(try app.transcribe())
            states.append(app.router.state())
            _ = fellBack(try app.transcribe()) // in the cool-down
            states.append(app.router.state())
            app.clock.advance(31)
            hub.up = true
            XCTAssertNotNil(done(try app.transcribe()))
            states.append(app.router.state())
            app.settle()
            XCTAssertEqual(app.listBytes, listBefore, "no address learned, nothing written (paths: \(withPaths))")
            // The speech requests, byte for byte (the round's keyless /health aside).
            let speech = hub.requests.filter { !($0.method == "GET" && $0.path == "/health" && $0.headers["authorization"] == nil) }
                .map { request -> String in
                    let headers = request.headers.filter { $0.key != "host" }.sorted { $0.key < $1.key }
                        .map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                    return "\(request.method) \(request.path) \(request.query.sorted { $0.key < $1.key })\n\(headers)\n"
                        + request.body.base64EncodedString()
                }
            return (speech, app.log.snapshot(), states, app.listBytes, hub, app)
        }
        let old = try run(withPaths: false)
        let new = try run(withPaths: true)
        XCTAssertEqual(new.requests, old.requests)
        XCTAssertEqual(new.counts.routed, old.counts.routed)
        XCTAssertEqual(new.counts.doneOnServer, old.counts.doneOnServer)
        XCTAssertEqual(new.counts.fallbacks, old.counts.fallbacks)
        XCTAssertEqual(new.counts.fallbacksByReason, old.counts.fallbacksByReason)
        XCTAssertEqual(new.counts.recent, old.counts.recent)
        XCTAssertEqual(new.counts.lastServer, old.counts.lastServer)
        XCTAssertEqual(new.states, old.states)
        // Linux's JSONEncoder orders keys per encoding: compare what the lists say.
        let saved = { (data: Data?) in data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [NSDictionary] }
        XCTAssertEqual(saved(new.list), saved(old.list))
        XCTAssertTrue(new.hub.keyed.allSatisfy { $0 != "GET /server/info" }, "/server/info is never asked of an older server")
        XCTAssertEqual(new.app.paths.status(for: "entry-1"), .olderServer(via: via(Self.lan, .localNetwork)),
                       "never an error for being old")
        XCTAssertEqual(new.app.connect.addAddress(host: Self.tailscale, to: "entry-1"), .unbound,
                       "Add an address… is refused for an older server")
    }

    func testOlderServerUpgradeBindsWithTheSavedKeyAndKeepsItsIDAndCounters() throws {
        let server = try hub(Self.lan, id: nil)
        let app = try app([Self.migrated()])
        XCTAssertNotNil(done(try app.transcribe()))
        app.settle()
        let before = app.listBytes
        XCTAssertNil(app.saved?.serverID)
        // The server is updated: it now reports its ID and addresses.
        server.id = Self.serverX
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        let saved = try XCTUnwrap(app.saved)
        XCTAssertEqual(saved.id, "entry-1", "same entry")
        XCTAssertEqual(saved.serverID, Self.serverX)
        XCTAssertEqual(saved.keyName, "my-macbook")
        XCTAssertEqual(saved.addresses, [
            ServerAddressRecord(host: Self.lan, network: .lan, source: .typed),
            ServerAddressRecord(host: Self.lan, network: .lan, source: .server),
            ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .server),
        ])
        XCTAssertNotEqual(app.listBytes, before)
        XCTAssertEqual(app.keys.keys, ["entry-1": PathTestApp.key], "the same Keychain item, no second key")
        XCTAssertNotNil(done(try app.transcribe()))
        XCTAssertEqual(app.log.snapshot().doneOnServer, 2)
        XCTAssertEqual(app.log.snapshot().lastServer?.id, "entry-1")
    }

    func testOlderServerUpgradeThatRefusesTheKeyStaysUnboundAndLearnsNothing() throws {
        let server = try hub(Self.lan, id: nil)
        let app = try app([Self.migrated()])
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        let before = app.listBytes
        server.id = Self.serverX
        server.acceptedKey = Self.otherKey
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.listBytes, before)
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.paths.status(for: "entry-1"),
                       .keyRefused(at: via(Self.lan, .localNetwork), authReason: "invalid_key", bound: false))
    }

    func testADowngradedBoundServerIsUnverifiedNoKeySentAddressesKept() throws {
        let lan = try hub(Self.lan, id: nil)
        let tailscale = try hub(Self.tailscale, id: nil)
        let app = try app([Self.bound()])
        let before = app.listBytes
        _ = fellBack(try app.transcribe())
        XCTAssertEqual(lan.keyed, [], "no key sent")
        XCTAssertEqual(tailscale.keyed, [], "no key sent")
        XCTAssertEqual(app.listBytes, before, "learned addresses stay")
        guard case .cantReach(let misses) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(misses.map(\.reason), [.unverified, .unverified])
        XCTAssertEqual(ServerPathRules.reasonText(.unverified, server: "speech-box", platform: nil, bound: true, host: Self.lan),
                       "Can't confirm this is speech-box. If it was downgraded, update Voice Hub there.")
    }

    // MARK: Provisional identity, refusal (R1–R6)

    func testR1AMigratedEntryWhoseAddressNowLeadsToAnotherServerThatRefusesTheKeyBindsNothing() throws {
        try hub(Self.lan, id: Self.serverY, key: Self.otherKey)
        let app = try app([Self.migrated()])
        let before = app.listBytes
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.listBytes, before, "preferences byte-identical")
        XCTAssertNil(app.saved?.serverID)
        XCTAssertEqual(app.saved?.addresses, Self.migrated().addresses, "no address merged")
        guard case .keyRefused(let at, _, let bound) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertFalse(bound)
        XCTAssertEqual(ServerPathRules.reasonText(.keyRefused(authReason: "invalid_key"), server: "speech-box", platform: nil,
                                                  bound: bound, host: at.host),
                       "Key refused at 198.51.100.10. The key was revoked, or another server answers at this address.")
    }

    func testR2AfterR1TheIntendedServerBindsAndIsNotCalledADifferentDevice() throws {
        try hub(Self.lan, id: Self.serverY, key: Self.otherKey)
        let app = try app([Self.migrated()])
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        try hub(Self.lan, id: Self.serverX)
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.saved?.serverID, Self.serverX)
        guard case .ready(_, let misses) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertFalse(misses.contains { $0.reason == .otherDevice })
    }

    func testR3AnAcceptedKeyWithoutAMatchingServerInfoBindsNothing() throws {
        for answer in [FakeVoiceHub.Info.other(Self.serverZ), .notFound, .unauthorized, .garbage, .hang] {
            let server = try hub(Self.lan, id: Self.serverY)
            server.info = answer
            let app = try self.app([Self.migrated()])
            let before = app.listBytes
            app.paths.checkOffMain(try XCTUnwrap(app.saved))
            XCTAssertNil(app.saved?.serverID, "\(answer)")
            XCTAssertEqual(app.listBytes, before, "\(answer)")
            server.stop()
        }
    }

    func testR4AHealthIDThatChangesBetweenChecksIsNeverCarriedOver() throws {
        let server = try hub(Self.lan, id: Self.serverX)
        server.info = .hang
        let app = try app([Self.migrated()])
        let before = app.listBytes
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertNil(app.saved?.serverID, "the first check saw X but could not confirm it")
        server.id = Self.serverY
        server.info = .other(Self.serverX)
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertNil(app.saved?.serverID, "X from the first check is not carried over to confirm the second")
        XCTAssertEqual(app.listBytes, before)
    }

    func testR5ARefusalOnOneAddressOfAnUnboundEntryDoesNotStopTheOthers() throws {
        let refusing = try hub(Self.lan, id: Self.serverY, key: Self.otherKey)
        try hub(Self.lan2, id: Self.serverX)
        let entry = SpeechServer(id: "entry-1", name: "", addresses: [
            ServerAddressRecord(host: Self.lan, network: .lan, source: .typed),
            ServerAddressRecord(host: Self.lan2, network: .lan, source: .typed),
        ])
        let app = try app([entry])
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.saved?.serverID, Self.serverX)
        XCTAssertFalse(refusing.log.contains("GET /server/info"))
    }

    func testR6HealthAloneWithoutAKeyNeverWritesAnything() throws {
        let server = try hub(Self.lan, id: Self.serverX)
        let app = try app([Self.migrated()], keys: false)
        let before = app.listBytes
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        _ = try app.transcribe()
        app.settle()
        XCTAssertEqual(app.listBytes, before)
        XCTAssertEqual(server.keyed, [], "no key exists, none is sent")
        XCTAssertTrue(server.log.allSatisfy { $0 == "GET /health" })
    }

    // MARK: Provisional identity, binding (S1–S4)

    func testS1AcceptedKeyAndMatchingServerInfoBindInOneWriteAndAFailingWriteLeavesNone() throws {
        try hub(Self.lan, id: Self.serverX)
        let app = try app([Self.migrated()])
        let writes = app.defaults.listWrites
        app.paths.checkOffMain(try XCTUnwrap(app.saved))
        XCTAssertEqual(app.defaults.listWrites - writes, 1, "server_id, addresses and key_name in one write")
        let saved = try XCTUnwrap(app.saved)
        XCTAssertEqual(saved.serverID, Self.serverX)
        XCTAssertEqual(saved.keyName, "my-macbook")
        XCTAssertTrue(saved.addresses.contains { $0.source == .server })

        // The same binding with the list write refused: none of it is saved, and the next check binds.
        let refused = try self.app([Self.migrated(id: "entry-2")])
        let previous = refused.listBytes
        refused.defaults.refuseList = true
        refused.paths.checkOffMain(try XCTUnwrap(refused.saved))
        XCTAssertEqual(refused.listBytes, previous, "the previous list, byte for byte")
        XCTAssertNil(refused.saved?.serverID)
        XCTAssertEqual(refused.paths.bindingProblem(for: "entry-2"), .unbound)
        refused.defaults.refuseList = false
        refused.paths.checkOffMain(try XCTUnwrap(refused.saved))
        XCTAssertEqual(refused.saved?.serverID, Self.serverX)

        // A new Add: a refused list write removes its Keychain item again; a refused Keychain adds nothing.
        try hub(Self.lan2, id: Self.serverY)
        let adding = try self.app([])
        let empty = adding.listBytes
        adding.defaults.refuseList = true
        XCTAssertEqual(adding.connect.add(host: Self.lan2, port: 8788, key: PathTestApp.key), .notSaved)
        XCTAssertEqual(adding.keys.keys, [:], "no Keychain item left from a failed Add")
        XCTAssertEqual(adding.listBytes, empty)
        adding.defaults.refuseList = false
        adding.keys.failure = .keychain(status: -25299)
        XCTAssertEqual(adding.connect.add(host: Self.lan2, port: 8788, key: PathTestApp.key), .notSaved)
        XCTAssertEqual(adding.listBytes, empty)
        adding.keys.failure = nil
        XCTAssertEqual(adding.connect.add(host: Self.lan2, port: 8788, key: PathTestApp.key), .added(id: "added-1", bound: true))
        XCTAssertEqual(adding.saved?.serverID, Self.serverY)
    }

    func testS2ABoundEntryNeverSendsItsKeyToAnotherDeviceAndKeepsItsBinding() throws {
        let other = try hub(Self.lan, id: Self.serverY)
        try hub(Self.tailscale)
        let app = try app([Self.bound()])
        XCTAssertNotNil(done(try app.transcribe()), "its own server answers on Tailscale")
        XCTAssertEqual(other.keyed, [], "another device: no key is sent to it")
        guard case .ready(_, let misses) = app.paths.status(for: "entry-1") else { return XCTFail() }
        XCTAssertEqual(misses.first?.reason, .otherDevice)
        // Refused key: the binding stays.
        let refusing = try self.app([Self.bound(id: "entry-2")])
        try hub(Self.lan, id: Self.serverX, key: Self.otherKey)
        refusing.paths.checkOffMain(try XCTUnwrap(refusing.saved))
        XCTAssertEqual(refusing.saved?.serverID, Self.serverX)
        // `/server/info` failing: the learned addresses stay.
        let failing = try self.app([Self.bound(id: "entry-3")])
        try hub(Self.lan, id: Self.serverX).info = .notFound
        let before = failing.saved?.addresses
        failing.paths.checkOffMain(try XCTUnwrap(failing.saved))
        XCTAssertEqual(failing.saved?.addresses, before)
        guard case .ready = failing.paths.status(for: "entry-3") else { return XCTFail() }
    }

    func testS3TheServerIDOfAnotherEntryBindsNothing() throws {
        try hub(Self.lan2, id: Self.serverX)
        let app = try app([Self.bound(id: "entry-1"), Self.migrated(id: "entry-2", host: Self.lan2)])
        let before = app.listBytes
        app.paths.checkOffMain(try XCTUnwrap(app.store.load().server(id: "entry-2")))
        XCTAssertEqual(app.listBytes, before)
        XCTAssertNil(app.store.load().server(id: "entry-2")?.serverID)
        XCTAssertEqual(app.paths.bindingProblem(for: "entry-2"), .sameServer(entryID: "entry-1"))
    }

    func testS4AnAddressThatMatchesABoundEntryJoinsItOnlyAfterItsKeyIsAccepted() throws {
        let joining = try hub(Self.lan2, id: Self.serverX, key: Self.otherKey)
        let app = try app([Self.bound()])
        let before = app.listBytes
        XCTAssertEqual(app.connect.add(host: Self.lan2, port: 8788, key: Self.otherKey),
                       .refused(.keyRefused(authReason: "invalid_key")), "the entry's own key is what must pass")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertEqual(app.store.load().servers.count, 1)
        joining.acceptedKey = PathTestApp.key
        XCTAssertEqual(app.connect.add(host: Self.lan2, port: 8788, key: Self.otherKey), .joined(id: "entry-1"))
        let saved = try XCTUnwrap(app.saved)
        XCTAssertEqual(app.store.load().servers.count, 1, "no second entry")
        XCTAssertTrue(saved.addresses.contains(ServerAddressRecord(host: Self.lan2, network: .lan, source: .typed)))
        XCTAssertEqual(app.keys.keys, ["entry-1": PathTestApp.key], "no new Keychain item")
        // Another device at the address: refused, and no key is sent to it.
        let stranger = try hub(Self.tailscale, id: Self.serverY)
        XCTAssertEqual(app.connect.addAddress(host: Self.tailscale, to: "entry-1"), .refused(.otherDevice))
        XCTAssertEqual(stranger.keyed, [])
    }
}

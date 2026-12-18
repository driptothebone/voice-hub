import XCTest
import VoiceHubControl
@testable import VoiceCore

/// The client's model of one server with several addresses (issue #80 PR 2):
/// the saved form, damaged entries, and the learn, merge and dedupe rules.
final class SpeechServerAddressRulesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: TestDefaults!

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServerAddressRulesTests") { TestDefaults(suite: $0, storage: .memory) }
        suiteName = throwaway.suite
        defaults = throwaway.defaults
    }

    override func tearDown() {
        assertNothingReachedThePlatform(defaults)
        defaults = nil
        ThrowawayDefaults.remove(suiteName)
        super.tearDown()
    }

    private var store: SpeechServerSettingsStore { SpeechServerSettingsStore(defaults: defaults) }

    static let serverID = ServerAddressSetTests.serverID
    static let otherID = ServerAddressSetTests.otherID

    /// What binding step 3 gives for `id`, reporting `addresses` (`lan`/`tailscale` hosts).
    static func verified(_ id: String = serverID, lan: [String] = ["192.0.2.10"], tailscale: [String] = ["100.64.0.5"],
                         keyName: String? = "macbook") throws -> VerifiedServerIdentity {
        let entries = lan.map { #"{"network":"lan","address":"\#($0)","open":true}"# }
            + tailscale.map { #"{"network":"tailscale","address":"\#($0)","dns_name":"speech-box.example.ts.net","open":true}"# }
        let data = ServerAddressSetTests.infoJSON(id: id, keyName: keyName, addresses: "[" + entries.joined(separator: ",") + "]")
        let report = try XCTUnwrap(ServerInfoReport.parse(data))
        return try VerifiedServerIdentity.verify(health: .candidate(id), info: report).get()
    }

    private func typed(_ host: String) -> ServerAddressRecord {
        ServerAddressRecord(host: host, network: .classify(host), source: .typed)
    }

    private func learned(_ host: String) -> ServerAddressRecord {
        ServerAddressRecord(host: host, network: .classify(host), source: .server,
                            dnsName: ServerNetwork.classify(host) == .tailscale ? "speech-box.example.ts.net" : nil)
    }

    // MARK: The saved form

    /// An entry of the earlier list (#85's `{id, name, reported_name, host,
    /// port}`) reads as one typed address, unbound, no key name, no paths:
    /// the same `id`, so the same Keychain item.
    func testAnEntryOfTheEarlierListIsUnboundWithItsOneTypedAddress() throws {
        let list = Data((#"[{"id":"e1","name":"Studio","reported_name":"studio","host":"100.64.0.7","port":18788},"#
            + #"{"id":"e2","name":"","host":"","port":8788}]"#).utf8)
        let servers = try XCTUnwrap(SpeechServerSettingsStore.strictList(list))
        XCTAssertEqual(servers.map(\.id), ["e1", "e2"])
        XCTAssertEqual(servers[0].addresses, [ServerAddressRecord(host: "100.64.0.7", network: .tailscale, source: .typed)])
        XCTAssertNil(servers[0].serverID)
        XCTAssertNil(servers[0].keyName)
        XCTAssertEqual(servers[0].lastPath, [])
        XCTAssertEqual(servers[0].endpoint, ServerEndpoint(host: "100.64.0.7", port: 18788), "routing unchanged")
        XCTAssertEqual(servers[1].addresses, [])
        XCTAssertEqual(servers[0], SpeechServer(id: "e1", name: "Studio", reportedName: "studio", host: "100.64.0.7", port: 18788))
        // Written back with no new key: the same bytes an earlier save wrote.
        let sorted = JSONEncoder()
        sorted.outputFormatting = .sortedKeys
        XCTAssertEqual(String(decoding: try sorted.encode(servers[1]), as: UTF8.self),
                       #"{"host":"","id":"e2","name":"","port":8788}"#)
        XCTAssertEqual(String(decoding: try sorted.encode(servers[0]), as: UTF8.self),
                       #"{"host":"100.64.0.7","id":"e1","name":"Studio","port":18788,"reported_name":"studio"}"#)
    }

    func testABoundEntryKeepsEverythingAcrossASaveAndALoad() throws {
        var settings = SpeechServerSettings(location: .servers, servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified())
        try settings.recordPath("a", fingerprint: "en0|198.51.100.0/24", host: "192.0.2.10")
        try store.save(settings)
        let loaded = SpeechServerSettingsStore(defaults: defaults).load()
        XCTAssertEqual(loaded, settings)
        let entry = try XCTUnwrap(loaded.server(id: "a"))
        XCTAssertEqual(entry.serverID, Self.serverID)
        XCTAssertEqual(entry.keyName, "macbook")
        XCTAssertEqual(entry.addresses, [typed("198.51.100.7"), learned("192.0.2.10"), learned("100.64.0.5")])
        XCTAssertEqual(entry.host, "198.51.100.7", "the first typed address, as the one-address routing uses")
        let saved = try XCTUnwrap(defaults.data(forKey: SpeechServerSettingsStore.serversKey))
        let object = try XCTUnwrap((try JSONSerialization.jsonObject(with: saved) as? [[String: Any]])?.first)
        // `key_item` is written only once this Mac replaced the entry's key.
        XCTAssertEqual(Set(object.keys), SpeechServer.savedKeys.subtracting(["key_item"]))
        XCTAssertEqual(object["host"] as? String, "198.51.100.7", "host stays written: the first typed address")
    }

    // MARK: Learning

    func testLearningReplacesOnlyTheServersAddressesAndTypedOnesStay() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified(lan: ["192.0.2.10", "198.51.100.7"]))
        XCTAssertEqual(settings.servers[0].addresses,
                       [typed("198.51.100.7"), learned("192.0.2.10"), learned("198.51.100.7"), learned("100.64.0.5")],
                       "a typed host the server also reports is kept once per source")
        try settings.join(address: "192.0.2.99", source: .found, to: "a", Self.verified(lan: ["192.0.2.10", "198.51.100.7"]))
        // The server now reports other addresses: only its own are replaced.
        try settings.learn("a", Self.verified(lan: ["192.0.2.20"], tailscale: []))
        XCTAssertEqual(settings.servers[0].addresses, [
            typed("198.51.100.7"), learned("192.0.2.20"),
            ServerAddressRecord(host: "192.0.2.99", network: .lan, source: .found),
        ], "the typed address survives the server no longer reporting it")
        // Reporting nothing removes every learned address, never a typed one.
        try settings.learn("a", Self.verified(lan: [], tailscale: []))
        XCTAssertEqual(settings.servers[0].addresses.map(\.source), [.typed, .found])
        XCTAssertNoThrow(try settings.removeAddress("198.51.100.7", source: .typed, from: "a"), "only the user removes it")
        XCTAssertEqual(settings.servers[0].addresses.map(\.source), [.found])
        XCTAssertThrowsError(try settings.removeAddress("192.0.2.20", source: .server, from: "a"))
    }

    func testAnUnboundEntryLearnsNothing() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        let before = settings
        XCTAssertThrowsError(try settings.learn("a", Self.verified())) { XCTAssertEqual($0 as? ServerBindingError, .unbound) }
        XCTAssertThrowsError(try settings.join(address: "192.0.2.10", source: .typed, to: "a", Self.verified())) {
            XCTAssertEqual($0 as? ServerBindingError, .unbound, "no Add an address… on an older/unbound entry")
        }
        XCTAssertEqual(settings, before)
    }

    func testTheHostSetterReplacesOnlyTypedAddresses() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified())
        try settings.recordPath("a", fingerprint: "en0|a", host: "198.51.100.7")
        try settings.recordPath("a", fingerprint: "en0|b", host: "192.0.2.10")
        var entry = settings.servers[0]
        entry.host = "198.51.100.8"   // what the earlier edit form does
        XCTAssertEqual(entry.addresses, [typed("198.51.100.8"), learned("192.0.2.10"), learned("100.64.0.5")])
        XCTAssertEqual(entry.lastPath, [ServerNetworkPath(fingerprint: "en0|b", host: "192.0.2.10")], "a gone host is forgotten")
        XCTAssertEqual(entry.serverID, Self.serverID, "an edit never unbinds")
        entry.host = entry.host
        XCTAssertEqual(entry.addresses.count, 3, "setting the same address changes nothing")
        entry.host = ""
        XCTAssertEqual(entry.host, "192.0.2.10", "no typed address: the first learned one")
    }

    // MARK: Binding and merging

    /// `/health` (or Bonjour) gives only a candidate: nothing binds or
    /// merges from it; the hint never changes the list.
    func testAHealthOrBonjourIDAloneNeverBindsOrMerges() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7"),
                                                      SpeechServer(id: "b", host: "198.51.100.8")])
        try settings.bind("a", Self.verified())
        let before = settings
        XCTAssertEqual(settings.entry(boundTo: Self.serverID.uppercased())?.id, "a", "the Already added hint")
        XCTAssertNil(settings.entry(boundTo: Self.otherID))
        XCTAssertEqual(settings, before, "a hint changes nothing")
        let report = try XCTUnwrap(ServerInfoReport.parse(ServerAddressSetTests.infoJSON()))
        // /server/info naming another server than /health did: no proof.
        XCTAssertEqual(VerifiedServerIdentity.verify(health: .candidate(Self.otherID), info: report), .failure(.otherDevice))
        XCTAssertEqual(VerifiedServerIdentity.verify(health: .olderServer, info: report), .failure(.olderServer))
        XCTAssertNil(settings.server(id: "b")?.serverID)
        XCTAssertEqual(settings, before)
    }

    func testBindingSetsTheIDAddressesAndKeyNameTogetherAndKeepsTheLocalID() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "local-1", host: "100.64.0.5")])
        try settings.bind("local-1", Self.verified())
        let entry = settings.servers[0]
        XCTAssertEqual(entry.id, "local-1", "the Keychain item server-local-1 and the counters keep their name")
        XCTAssertEqual(entry.serverID, Self.serverID)
        XCTAssertEqual(entry.keyName, "macbook")
        XCTAssertEqual(entry.reportedName, "speech-box")
        XCTAssertEqual(entry.addresses, [typed("100.64.0.5"), learned("192.0.2.10"), learned("100.64.0.5")])
        XCTAssertEqual(entry.endpoint, ServerEndpoint(host: "100.64.0.5", port: 8788), "routing unchanged until PR 3")
    }

    func testABoundIDIsNeverChangedByACheck() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified())
        let before = settings
        let changes: [(inout SpeechServerSettings) throws -> Void] = [{ (s: inout SpeechServerSettings) in try s.bind("a", Self.verified(Self.otherID)) },
                       { (s: inout SpeechServerSettings) in try s.learn("a", Self.verified(Self.otherID)) },
                       { (s: inout SpeechServerSettings) in
                           try s.join(address: "192.0.2.50", source: .typed, to: "a", Self.verified(Self.otherID)) }]
        for change in changes {
            XCTAssertThrowsError(try change(&settings)) { XCTAssertEqual($0 as? ServerBindingError, .otherDevice) }
            XCTAssertEqual(settings, before)
        }
    }

    func testTheSameServerIsNeverBoundToTwoEntries() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7"),
                                                      SpeechServer(id: "b", host: "100.64.0.5")])
        try settings.bind("a", Self.verified())
        let before = settings
        XCTAssertThrowsError(try settings.bind("b", Self.verified())) {
            XCTAssertEqual($0 as? ServerBindingError, .sameServer(entryID: "a"))
        }
        XCTAssertEqual(settings, before, "nothing bound, nothing merged")
        // A new Add of an address of that server: not added as a second entry.
        XCTAssertThrowsError(try settings.add(SpeechServer(id: "c", host: "192.0.2.10"), verified: Self.verified())) {
            XCTAssertEqual($0 as? ServerBindingError, .sameServer(entryID: "a"))
        }
        XCTAssertEqual(settings, before)
        // It joins the bound entry instead (after that entry's key passed there).
        try settings.join(address: "192.0.2.77", source: .typed, to: "a", Self.verified())
        XCTAssertEqual(settings.servers.map(\.id), ["a", "b"])
        XCTAssertEqual(settings.servers[0].addresses.filter { $0.source == .typed }.map(\.host), ["198.51.100.7", "192.0.2.77"])
        try settings.join(address: "192.0.2.77", source: .typed, to: "a", Self.verified())
        XCTAssertEqual(settings.servers[0].addresses.filter { $0.host == "192.0.2.77" }.count, 1, "no duplicate")
    }

    func testAddBindsInTheSameChangeOrAddsAnOlderServerUnbound() throws {
        var settings = SpeechServerSettings()
        try settings.add(SpeechServer(id: "n", host: "100.64.0.5"), verified: Self.verified())
        XCTAssertEqual(settings.servers[0].serverID, Self.serverID)
        XCTAssertEqual(settings.servers[0].addresses.count, 3, "added over Tailscale, it also gets the LAN address")
        try settings.add(SpeechServer(id: "old", host: "100.64.0.6"), verified: nil)
        XCTAssertNil(settings.servers[1].serverID, "an older server: legacy mode")
        XCTAssertEqual(settings.servers[1].addresses, [typed("100.64.0.6")])
        var bound = SpeechServer(id: "x", host: "100.64.0.8")
        bound.serverID = Self.otherID
        XCTAssertThrowsError(try settings.add(bound, verified: nil), "an ID never comes from outside the binding steps")
        XCTAssertThrowsError(try settings.add(SpeechServer(id: "n", host: "100.64.0.9"), verified: nil), "id in use")
    }

    func testInvalidAddressesAreRefused() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified())
        let before = settings
        for bad in ["speech-box.local", "127.0.0.1", "::1", "192.0.2.10:8788", ""] {
            XCTAssertThrowsError(try settings.join(address: bad, source: .typed, to: "a", Self.verified()), bad)
        }
        XCTAssertThrowsError(try settings.join(address: "192.0.2.5", source: .server, to: "a", Self.verified()))
        XCTAssertThrowsError(try settings.join(address: "192.0.2.5", source: .typed, dnsName: "x.example", to: "a", Self.verified()),
                             "a DNS name only for a Tailscale address")
        XCTAssertEqual(settings, before)
    }

    // MARK: Limits

    func testAddressesAreCappedAndTypedOnesComeFirst() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.1")])
        try settings.bind("a", Self.verified(lan: (1...30).map { "192.0.2.\($0)" }, tailscale: []))
        XCTAssertEqual(settings.servers[0].addresses.count, SpeechServer.maximumAddresses)
        XCTAssertEqual(settings.servers[0].addresses.first, typed("198.51.100.1"))
        for index in 2...SpeechServer.maximumAddresses {
            try settings.join(address: "198.51.100.\(index)", source: .typed, to: "a",
                              Self.verified(lan: (1...30).map { "192.0.2.\($0)" }, tailscale: []))
        }
        XCTAssertEqual(settings.servers[0].addresses.map(\.source), Array(repeating: .typed, count: SpeechServer.maximumAddresses),
                       "typed addresses take the room first; learned ones fill what is left")
        XCTAssertThrowsError(try settings.join(address: "198.51.100.200", source: .typed, to: "a", Self.verified())) {
            XCTAssertEqual($0 as? ServerBindingError, .tooManyAddresses)
        }
        try store.save(settings)
        XCTAssertEqual(store.load(), settings)
    }

    func testSixteenNetworksAreRememberedMostRecentFirst() throws {
        var settings = SpeechServerSettings(servers: [SpeechServer(id: "a", host: "198.51.100.7")])
        try settings.bind("a", Self.verified())
        for index in 1...20 {
            try settings.recordPath("a", fingerprint: "en0|net\(index)", host: index.isMultiple(of: 2) ? "192.0.2.10" : "100.64.0.5")
        }
        let paths = settings.servers[0].lastPath
        XCTAssertEqual(paths.count, SpeechServer.maximumNetworks)
        XCTAssertEqual(paths.first?.fingerprint, "en0|net20")
        XCTAssertEqual(paths.last?.fingerprint, "en0|net5", "the least recently used went first")
        XCTAssertFalse(try settings.recordPath("a", fingerprint: "en0|net20", host: "192.0.2.10"), "same path: no write needed")
        XCTAssertTrue(try settings.recordPath("a", fingerprint: "en0|net5", host: "192.0.2.10"))
        XCTAssertEqual(settings.servers[0].lastPath.first, ServerNetworkPath(fingerprint: "en0|net5", host: "192.0.2.10"))
        XCTAssertEqual(settings.servers[0].lastPath.count, SpeechServer.maximumNetworks)
        XCTAssertThrowsError(try settings.recordPath("a", fingerprint: "en0|x", host: "192.0.2.250"), "not an address")
        XCTAssertThrowsError(try settings.recordPath("a", fingerprint: "has space", host: "192.0.2.10"))
        // The server stops reporting an address: its paths are forgotten.
        try settings.learn("a", Self.verified(lan: [], tailscale: ["100.64.0.5"]))
        XCTAssertFalse(settings.servers[0].lastPath.contains { $0.host == "192.0.2.10" })
        try store.save(settings)
        XCTAssertEqual(store.load(), settings)
    }

    func testThirtyTwoServersAtMost() throws {
        var settings = SpeechServerSettings(servers: (0..<SpeechServerSettings.maximumServers).map {
            SpeechServer(id: "s\($0)", host: "198.51.100.\($0 + 1)")
        })
        XCTAssertThrowsError(try settings.add(SpeechServer(id: "one-more", host: "198.51.100.200"), verified: nil)) {
            XCTAssertEqual($0 as? ServerBindingError, .tooManyServers)
        }
        try store.save(settings)
        XCTAssertEqual(store.load().servers.count, SpeechServerSettings.maximumServers)
        settings.servers.append(SpeechServer(id: "one-more", host: "198.51.100.200"))
        XCTAssertThrowsError(try store.save(settings))
        // A saved list longer than this build ever writes is another format.
        let long = try JSONEncoder().encode(settings.servers)
        XCTAssertNil(SpeechServerSettingsStore.strictList(long))
    }

    func testSaveRefusesEntriesThisBuildWouldNeverWrite() throws {
        var unboundLearned = SpeechServer(id: "a", host: "198.51.100.7")
        unboundLearned.addresses.append(learned("192.0.2.10"))
        var unboundKeyName = SpeechServer(id: "b", host: "198.51.100.7")
        unboundKeyName.keyName = "macbook"
        var badID = SpeechServer(id: "c", host: "198.51.100.7")
        badID.serverID = "speech-box"
        var secretName = SpeechServer(id: "d", host: "198.51.100.7")
        secretName.serverID = Self.serverID
        secretName.keyName = "vhk_abcd1234_secret"
        var tooManyPaths = SpeechServer(id: "e", host: "198.51.100.7")
        tooManyPaths.lastPath = (0...SpeechServer.maximumNetworks).map {
            ServerNetworkPath(fingerprint: "en0|\($0)", host: "198.51.100.7")
        }
        var strayPath = SpeechServer(id: "f", host: "198.51.100.7")
        strayPath.lastPath = [ServerNetworkPath(fingerprint: "en0|x", host: "192.0.2.99")]
        var misclassified = SpeechServer(id: "g", host: "198.51.100.7")
        misclassified.addresses.append(ServerAddressRecord(host: "100.64.0.9", network: .lan, source: .typed))
        for server in [unboundLearned, unboundKeyName, badID, secretName, tooManyPaths, strayPath, misclassified] {
            XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: [server])), server.id)
        }
        XCTAssertNil(defaults.object(forKey: SpeechServerSettingsStore.serversKey), "nothing was written")
    }

    // MARK: Damaged entries

    /// Values of the right type that this build would not write: the entry
    /// keeps its place and id, is never used, refuses every check, and is
    /// written back as it was saved when the rest of the list changes.
    func testADamagedEntryStaysInPlaceUnusableAndIsWrittenBackUnchanged() throws {
        let damaged = [
            #"{"id":"d1","name":"Bad port","host":"192.0.2.10","port":70000}"#,
            #"{"id":"d2","name":"","host":"speech-box.local","port":8788}"#,
            #"{"id":"d3","name":"","host":"192.0.2.10","port":8788,"server_id":"speech-box"}"#,
            #"{"id":"d4","name":"","host":"192.0.2.10","port":8788,"key_name":"macbook"}"#,
            #"{"id":"d5","name":"","host":"192.0.2.99","port":8788,"addresses":[{"host":"192.0.2.10","network":"lan","source":"typed"}]}"#,
            #"{"id":"d6","name":"","host":"192.0.2.10","port":8788,"last_path":[{"fingerprint":"en0|x","host":"192.0.2.77"}]}"#,
            #"{"id":"d7","name":"","host":"192.0.2.10","port":8788,"server_id":"\#(Self.serverID)","addresses":[{"host":"192.0.2.10","network":"lan","source":"typed"},{"host":"192.0.2.10","network":"lan","source":"typed"}]}"#,
            #"{"id":"d8","name":"","host":"100.64.0.5","port":8788,"addresses":[{"host":"100.64.0.5","network":"lan","source":"typed"}]}"#,
        ]
        let good = #"{"id":"ok","name":"","host":"198.51.100.7","port":8788}"#
        let list = Data(("[" + ([good] + damaged).joined(separator: ",") + "]").utf8)
        defaults.set("servers", forKey: SpeechServerSettingsStore.locationKey)
        defaults.set(list, forKey: SpeechServerSettingsStore.serversKey)
        var settings = store.load()
        XCTAssertFalse(store.savedListUnreadable, "a damaged entry is not an unknown list")
        XCTAssertEqual(settings.servers.map(\.id), ["ok", "d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8"])
        XCTAssertEqual(settings.servers.filter(\.isDamaged).map(\.id), ["d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8"])
        XCTAssertEqual(settings.usableServers.map(\.id), ["ok"])
        for server in settings.servers where server.isDamaged {
            XCTAssertNil(server.endpoint, server.id)
            XCTAssertNil(server.serverID, server.id)
            XCTAssertEqual(server.addresses, [], server.id)
            XCTAssertThrowsError(try settings.bind(server.id, Self.verified())) {
                XCTAssertEqual($0 as? ServerBindingError, .damagedEntry)
            }
        }
        XCTAssertEqual(settings.servers[1].name, "Bad port")
        // Another change saves the list: every damaged entry is written back as read.
        settings.move(id: "ok", by: 20)
        try store.save(settings)
        let saved = try XCTUnwrap(defaults.data(forKey: SpeechServerSettingsStore.serversKey))
        let objects = try JSONDecoder().decode([JSONValue].self, from: saved)
        let originals = try damaged.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        XCTAssertEqual(Array(objects.prefix(damaged.count)), originals, "kept as saved, in place")
        XCTAssertEqual(store.load().servers.map(\.id), ["d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8", "ok"])
        // The user typing a new address for one repairs it (the earlier edit form).
        var reloaded = store.load()
        var repaired = try XCTUnwrap(reloaded.server(id: "d2"))
        repaired.host = "198.51.100.9"
        reloaded.upsert(repaired)
        try store.save(reloaded)
        XCTAssertEqual(store.load().server(id: "d2")?.isDamaged, false)
        XCTAssertEqual(store.load().server(id: "d2")?.endpoint, ServerEndpoint(host: "198.51.100.9", port: 8788))
    }

    // MARK: No secret in preferences

    func testNoKeyEverEntersThePreferencesOnlyItsName() throws {
        let secret = "vhk_dummy_neverInDefaultsXYZ"
        let keys = MemoryServerKeyStore()
        var settings = SpeechServerSettings(location: .servers)
        try settings.add(SpeechServer(id: "a", host: "100.64.0.5"), verified: Self.verified())
        try store.addEntry(settings, id: "a", key: secret, keyStore: keys)
        XCTAssertEqual(keys.savedKey(of: "a", in: store), secret)
        let saved = defaults.persistentDomain(forName: suiteName) ?? [:]
        XCTAssertEqual(Set(saved.keys), [SpeechServerSettingsStore.locationKey, SpeechServerSettingsStore.serversKey])
        for value in saved.values {
            let text = (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            XCTAssertFalse(text.contains("neverInDefaults"), text)
            XCTAssertFalse(text.contains("vhk_"), text)
        }
        XCTAssertEqual(store.load().server(id: "a")?.keyName, "macbook")
    }
}

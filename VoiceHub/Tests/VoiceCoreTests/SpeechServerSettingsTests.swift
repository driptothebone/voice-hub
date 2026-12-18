import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import VoiceCore

/// The saved speech server list, each server's own key, and the key format.
final class SpeechServerSettingsTests: XCTestCase {
    private var suiteName = ""
    private var defaults: TestDefaults!

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServerSettingsTests") { TestDefaults(suite: $0, storage: .memory) }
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

    // MARK: The list

    func testFreshInstallUsesThisMacWithNoServers() {
        let settings = store.load()
        XCTAssertEqual(settings, SpeechServerSettings(location: .thisMac, servers: []))
        XCTAssertFalse(settings.usesServers)
    }

    func testAnyNumberOfNamedServersSurviveASaveAndLoadInOrder() throws {
        let servers = (1...5).map { index in
            SpeechServer(id: "s\(index)", name: index == 2 ? "" : "Server \(index)",
                         reportedName: index == 2 ? "laptop" : nil, host: "100.64.0.\(index)", port: 8788 + index)
        }
        try store.save(SpeechServerSettings(location: .servers, servers: servers))
        let loaded = SpeechServerSettingsStore(defaults: defaults).load()
        XCTAssertEqual(loaded.location, .servers)
        XCTAssertEqual(loaded.servers, servers)
        XCTAssertEqual(loaded.servers.map(\.displayName), ["Server 1", "laptop", "Server 3", "Server 4", "Server 5"])
        XCTAssertEqual(loaded.usableServers.count, 5)
        XCTAssertTrue(loaded.usesServers)
        XCTAssertEqual(loaded.servers[0].endpoint?.baseURL.absoluteString, "http://100.64.0.1:8789")
    }

    func testDisplayNameIsTheUsersThenTheServersThenTheAddress() {
        XCTAssertEqual(SpeechServer(name: "Studio", reportedName: "studio-linux", host: "100.64.0.7").displayName, "Studio")
        XCTAssertEqual(SpeechServer(reportedName: "studio-linux", host: "100.64.0.7").displayName, "studio-linux")
        XCTAssertEqual(SpeechServer(host: "100.64.0.7").displayName, "100.64.0.7")
        XCTAssertEqual(SpeechServer().displayName, "Speech server")
    }

    func testNamesAreCleaned() throws {
        XCTAssertEqual(SpeechServer.cleanName("  Studio \n\t Linux  "), "Studio Linux")
        XCTAssertNil(SpeechServer.cleanName(" \n "))
        XCTAssertNil(SpeechServer.cleanName(nil))
        XCTAssertEqual(SpeechServer.cleanName(String(repeating: "x", count: 200))?.count, SpeechServer.maximumNameLength)
        try store.save(SpeechServerSettings(servers: [SpeechServer(id: "a", name: "  Kitchen\u{7}Pi ", reportedName: "\n",
                                                                   host: "100.64.0.1")]))
        XCTAssertEqual(store.load().servers.first?.name, "Kitchen Pi")
        XCTAssertNil(store.load().servers.first?.reportedName)
    }

    func testAddMoveAndRemoveKeepTheOrder() {
        var settings = SpeechServerSettings(servers: ["a", "b", "c"].map { SpeechServer(id: $0, host: "100.64.0.1") })
        settings.move(id: "c", by: -1)
        XCTAssertEqual(settings.servers.map(\.id), ["a", "c", "b"])
        settings.move(id: "a", by: -1)
        XCTAssertEqual(settings.servers.map(\.id), ["a", "c", "b"], "the first stays first")
        settings.move(id: "a", by: 5)
        XCTAssertEqual(settings.servers.map(\.id), ["c", "b", "a"], "past the end stops at the end")
        var renamed = settings.servers[1]
        renamed.name = "Renamed"
        settings.upsert(renamed)
        XCTAssertEqual(settings.servers.map(\.id), ["c", "b", "a"], "an edit keeps its place")
        settings.upsert(SpeechServer(id: "d", host: "100.64.0.4"))
        XCTAssertEqual(settings.servers.map(\.id), ["c", "b", "a", "d"], "a new server goes last")
        settings.remove(id: "b")
        XCTAssertEqual(settings.servers.map(\.id), ["c", "a", "d"])
        XCTAssertEqual(settings.server(id: "a")?.id, "a")
        XCTAssertNil(settings.server(id: "b"))
    }

    func testIPv6AddressesAreBracketedInTheURL() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [SpeechServer(id: "v6", host: "[2001:DB8::7]")]))
        let loaded = store.load().servers[0]
        XCTAssertEqual(loaded.host, "2001:db8::7")
        XCTAssertEqual(loaded.endpoint?.baseURL.absoluteString, "http://[2001:db8::7]:8788")
        XCTAssertEqual(loaded.endpoint?.baseURL.port, 8788)
    }

    func testOnlyNumericAddressesAreAccepted() {
        for good in ["100.64.0.1", "198.51.100.20", "127.0.0.1", "::1", "2001:db8::1", "[::1]"] {
            XCTAssertNotNil(ServerAddress.normalizedHost(good), good)
        }
        // The server refuses DNS names (MagicDNS included) in Host.
        for bad in ["", " ", "studio", "studio.tail1234.ts.net", "localhost", "100.64.0", "256.1.1.1", "100.64.0.1:8788",
                    "http://100.64.0.1", "2001:db8::1%en0", "[::1", "1.2.3.4 5", "::g"] {
            XCTAssertNil(ServerAddress.normalizedHost(bad), bad)
        }
    }

    func testInvalidValuesAreRefusedAndNothingIsWritten() throws {
        XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: [SpeechServer(id: "a", host: "studio.local")]))) {
            XCTAssertEqual($0 as? ServerSettingsError, .invalidHost)
        }
        for port in [0, 80, 1023, 65536] {
            XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: [SpeechServer(id: "a", host: "100.64.0.1", port: port)]))) {
                XCTAssertEqual($0 as? ServerSettingsError, .invalidPort)
            }
        }
        let twice = SpeechServer(id: "same", host: "100.64.0.1")
        XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: [twice, twice]))) {
            XCTAssertEqual($0 as? ServerSettingsError, .invalidList)
        }
        XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: [SpeechServer(id: "", host: "100.64.0.1")])))
        let tooMany = (0...SpeechServerSettings.maximumServers).map { SpeechServer(id: "s\($0)") }
        XCTAssertThrowsError(try store.save(SpeechServerSettings(servers: tooMany)))
        XCTAssertEqual(store.load(), SpeechServerSettings(), "nothing was written")
    }

    func testServersCanBeChosenBeforeAnAddressIsTyped() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [SpeechServer(id: "a")]))
        let loaded = store.load()
        XCTAssertEqual(loaded.location, .servers)
        XCTAssertTrue(loaded.usableServers.isEmpty)
        XCTAssertFalse(loaded.usesServers, "no address yet, so speech stays on this Mac")
    }

    func testDamagedSavedValuesReadAsDefaults() {
        defaults.set("cloud", forKey: SpeechServerSettingsStore.locationKey)
        defaults.set(Data("{not a list".utf8), forKey: SpeechServerSettingsStore.serversKey)
        XCTAssertEqual(store.load(), SpeechServerSettings())

        // One bad entry keeps its place without an address; a repeated id is dropped.
        let list = #"[{"id":"a","name":"A","host":"studio.local","port":70000},"#
            + #"{"id":"b","name":"B","host":"100.64.0.2","port":8789},{"id":"a","name":"again","host":"100.64.0.3","port":8788}]"#
        defaults.set(Data(list.utf8), forKey: SpeechServerSettingsStore.serversKey)
        defaults.set("servers", forKey: SpeechServerSettingsStore.locationKey)
        let loaded = store.load()
        XCTAssertEqual(loaded.servers.map(\.id), ["a", "b"])
        XCTAssertEqual(loaded.servers[0].host, "")
        XCTAssertEqual(loaded.servers[0].port, 8788)
        XCTAssertEqual(loaded.usableServers.map(\.id), ["b"])
    }

    func testEngineChoiceWireValuesAreStable() {
        XCTAssertEqual(SpeechEngineLocation.allCases.map(\.rawValue), ["this_mac", "servers"])
    }

    func testNoKeyIsEverSavedInPreferences() throws {
        let key = "vhk_abcd1234_neverInDefaultsXYZ"
        let keys = MemoryServerKeyStore()
        try keys.saveKey(key, server: "a")
        try store.save(SpeechServerSettings(location: .servers, servers: [SpeechServer(id: "a", host: "100.64.0.1")]))
        let saved = defaults.persistentDomain(forName: suiteName) ?? [:]
        XCTAssertEqual(Set(saved.keys), [SpeechServerSettingsStore.locationKey, SpeechServerSettingsStore.serversKey])
        for value in saved.values {
            let text = (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            XCTAssertFalse(text.contains("neverInDefaults"))
            XCTAssertFalse(text.lowercased().contains("key"), text)
        }
    }

    func testEveryServerHasItsOwnKey() throws {
        let keys = MemoryServerKeyStore()
        try keys.saveKey("vhk_aaaaaaaa_one", server: "a")
        try keys.saveKey("vhk_bbbbbbbb_two", server: "b")
        XCTAssertEqual(try keys.loadKey(server: "a"), "vhk_aaaaaaaa_one")
        XCTAssertEqual(try keys.loadKey(server: "b"), "vhk_bbbbbbbb_two")
        try keys.deleteKey(server: "a")
        XCTAssertFalse(keys.hasKey(server: "a"))
        XCTAssertTrue(keys.hasKey(server: "b"))
        XCTAssertThrowsError(try keys.saveKey("has a space", server: "a"))
    }

    func testKeyFormat() {
        XCTAssertEqual(ServerKeyFormat.normalized("  vhk_abcd1234_secret-_~\n"), "vhk_abcd1234_secret-_~")
        XCTAssertEqual(ServerKeyFormat.normalized("plain-env-override-token"), "plain-env-override-token")
        for bad in ["", "   ", "vhk_ab cd", "vhk_\u{0}x", "vhk_é", "line\r\nX-Injected: 1",
                    String(repeating: "k", count: ServerKeyFormat.maximumLength + 1)] {
            XCTAssertNil(ServerKeyFormat.normalized(bad), bad.debugDescription)
        }
    }
}

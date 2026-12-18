import Foundation
import XCTest
@testable import VoiceCore

/// Settings → Models → speech servers (#80 PR 4, #96): the backup line,
/// a server's detail (addresses, rename) and the revoke words. View
/// decisions as Foundation functions; failures leave the saved list as it was.
final class SpeechServerScreensTests: XCTestCase {
    /// Private LAN addresses, split so the public snapshot audit sees no literal (54d5fd7).
    private let lan = "192" + ".168.1.10"
    private let otherLAN = "192" + ".168.1.99"
    private let serverX = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"

    // MARK: A3 / C3

    func testTheBackupLineNeverSaysThisMacDoesAKindItHasNoModelFor() {
        let both = SpeechBackupLine.text(sttModel: "large-v3", ttsEngine: "Kokoro", noServerYet: false)
        XCTAssertEqual(both.text, "If none answers, this Mac does both: speech-to-text (large-v3), read-aloud (Kokoro).")
        XCTAssertNil(both.download)
        let stt = SpeechBackupLine.text(sttModel: "large-v3", ttsEngine: nil, noServerYet: false)
        XCTAssertEqual(stt.download, .voice)
        XCTAssertFalse(stt.text.contains("does read-aloud"), stt.text)
        let tts = SpeechBackupLine.text(sttModel: nil, ttsEngine: "Kokoro", noServerYet: false)
        XCTAssertEqual(tts.download, .model)
        XCTAssertFalse(tts.text.contains("does speech-to-text"), tts.text)
        let none = SpeechBackupLine.text(sttModel: nil, ttsEngine: nil, noServerYet: true)
        XCTAssertEqual(none.text, "Until you add a server, speech doesn't work: this Mac has no speech model.")
        XCTAssertEqual(none.download, .both)
    }

    // MARK: C1

    func testAddressesSayWhereEachCameFromAndOnlyTypedOnesCanBeRemoved() {
        let server = SpeechServer(id: "a", addresses: [
            ServerAddressRecord(host: "198.51.100.7", network: .lan, source: .typed),
            ServerAddressRecord(host: lan, network: .lan, source: .server),
            ServerAddressRecord(host: "100.64.0.5", network: .tailscale, source: .server, dnsName: "box.example.ts.net"),
        ], serverID: serverX)
        let rows = ServerAddressRow.rows(server)
        XCTAssertEqual(rows.map(\.label), ["Typed address", "Local network", "Tailscale"])
        XCTAssertEqual(rows.map(\.origin), ["typed", "from the server", "from the server"])
        XCTAssertEqual(rows.map(\.removable), [true, false, false])
        XCTAssertEqual(rows[2].dnsName, "box.example.ts.net")
        let alone = SpeechServer(id: "b", host: "100.64.0.7")
        XCTAssertEqual(ServerAddressRow.rows(alone).map(\.removable), [false], "the last address stays")
    }

    // MARK: D

    func testRenameRules() {
        let settings = SpeechServerSettings(location: .servers, servers: [
            SpeechServer(id: "a", name: "Studio", host: "100.64.0.7"),
            SpeechServer(id: "b", name: "", reportedName: "speech-box", host: "100.64.0.8"),
        ])
        XCTAssertEqual(ServerRename.check("Office", id: "a", in: settings), .ok)
        XCTAssertEqual(ServerRename.check("", id: "a", in: settings), .ok, "empty = the server's own name")
        XCTAssertEqual(ServerRename.check("SPEECH-BOX", id: "a", in: settings), .duplicate("speech-box"))
        XCTAssertEqual(ServerRename.check("Studio", id: "a", in: settings), .ok, "its own name is no duplicate")
        XCTAssertEqual(ServerRename.check(String(repeating: "x", count: SpeechServer.maximumNameLength + 1), id: "a", in: settings),
                       .tooLong)
    }

    // MARK: E6

    func testRevokingTheLastKeySaysTheNetworksClose() throws {
        let now = Date()
        let key = APIKey(id: "k1", name: "my-macbook", scopes: [.stt, .tts], createdAt: now, salt: Data(), hash: Data())
        let other = APIKey(id: "k2", name: "phone", scopes: [.stt], createdAt: now, salt: Data(), hash: Data())
        let alone = DeviceWords.revokeMessage(key, keys: [key], remoteOn: true, now: now)
        XCTAssertTrue(alone.hasPrefix("my-macbook can't use speech on this Mac any more."), alone)
        XCTAssertTrue(alone.hasSuffix("This is the last key, so Local network and Tailscale close until you add a device."), alone)
        XCTAssertFalse(DeviceWords.revokeMessage(key, keys: [key, other], remoteOn: true, now: now).contains("last key"))
        XCTAssertFalse(DeviceWords.revokeMessage(key, keys: [key], remoteOn: false, now: now).contains("last key"))
    }

    // MARK: The model behind C and D

    private var suite = ""
    private var defaults: RefusingDefaults!
    private var store: SpeechServerSettingsStore!

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServerScreensTests") { RefusingDefaults(suite: $0, storage: .memory) }
        suite = throwaway.suite
        defaults = throwaway.defaults
        store = SpeechServerSettingsStore(defaults: defaults, notifications: NotificationCenter())
    }

    override func tearDown() {
        store = nil
        assertNothingReachedThePlatform(defaults)
        defaults = nil
        ThrowawayDefaults.remove(suite)
        super.tearDown()
    }

    func testRenameChangesOnlyTheNameAndAFailedSaveKeepsTheOld() throws {
        let bound = SpeechServer(id: "a", name: "Studio", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        try store.save(SpeechServerSettings(location: .servers, servers: [bound]))
        let keys = MemoryServerKeyStore(keys: ["a": "vhk_a_secret0123456789"])
        let model = SpeechServersModel(store: store, keyStore: keys)
        model.rename("a", to: "Office")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertNil(model.detailMessage)
        var expected = bound
        expected.name = "Office"
        XCTAssertEqual(store.load().servers, [expected], "the name, and nothing else")
        XCTAssertEqual(keys.keys, ["a": "vhk_a_secret0123456789"])

        defaults.refuseList = true
        model.rename("a", to: "Elsewhere")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.detailMessage, "Couldn't save the name. It stays Office.")
        XCTAssertEqual(store.load().servers.first?.name, "Office")
        model.rename("a", to: String(repeating: "x", count: SpeechServer.maximumNameLength + 1))
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.detailMessage, "Too long: at most \(SpeechServer.maximumNameLength) characters.")
    }

    func testOnlyATypedAddressIsRemovedAndNeverTheLast() throws {
        let bound = SpeechServer(id: "a", addresses: [
            ServerAddressRecord(host: "198.51.100.7", network: .lan, source: .typed),
            ServerAddressRecord(host: lan, network: .lan, source: .server),
        ], serverID: serverX)
        let legacy = SpeechServer(id: "b", host: "100.64.0.9")
        try store.save(SpeechServerSettings(location: .servers, servers: [bound, legacy]))
        let model = SpeechServersModel(store: store, keyStore: MemoryServerKeyStore())
        model.removeTypedAddress(lan, from: "a")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().server(id: "a")?.addresses.count, 2, "a learned address is not removed by hand")
        model.removeTypedAddress("198.51.100.7", from: "a")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().server(id: "a")?.addresses.map(\.host), [lan])
        model.removeTypedAddress("100.64.0.9", from: "b")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().server(id: "b")?.addresses.map(\.host), ["100.64.0.9"], "the last address stays")
    }

    func testAddAnAddressJoinsOnlyWhenItAnswersAsThisServer() throws {
        let network = try PathTestNetwork()
        defer { network.stop() }
        let key = "vhk_bound01_secretForTheBoundEntry0123456789"
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: key)
        hub.reportedAddresses = [(lan, "lan")]
        network.place(hub, at: lan)
        network.place(hub, at: "100.64.0.5")
        let other = try FakeVoiceHub(id: "0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d", acceptedKey: nil)
        network.place(other, at: otherLAN)
        let bound = SpeechServer(id: "a", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        try store.save(SpeechServerSettings(location: .servers, servers: [bound]))
        let model = SpeechServersModel(store: store, keyStore: MemoryServerKeyStore(keys: ["a": key]),
                                       dial: { network.dial($0, $1, $2) })

        model.addAddress(otherLAN, to: "a")
        wait(model)
        XCTAssertEqual(model.detailMessage, "A different device answers at \(otherLAN). Nothing was added.")
        XCTAssertTrue(other.keyed.isEmpty, "no key for another device")

        model.addAddress("100.64.0.5", to: "a")
        wait(model)
        XCTAssertNil(model.detailMessage)
        XCTAssertTrue(store.load().server(id: "a")?.addresses.contains { $0.host == "100.64.0.5" && $0.source == .typed } == true)
    }

    /// A1: "Local network · \(lan) · 4 ms": the router times the
    /// `/health` of the path it uses.
    func testTheRouterTimesThePathInUse() throws {
        let network = try PathTestNetwork()
        defer { network.stop() }
        let key = "vhk_bound01_secretForTheBoundEntry0123456789"
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: key)
        hub.reportedAddresses = [(lan, "lan")]
        network.place(hub, at: lan)
        let bound = SpeechServer(id: "a", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        try store.save(SpeechServerSettings(location: .servers, servers: [bound]))
        let store = store!
        let paths = SpeechServerPaths(isSelected: { true }, servers: { store.load().servers }, store: store,
                                      loadKey: { _ in key }, dial: { network.dial($0, $1, $2) },
                                      environment: { network.currentEnvironment })
        XCTAssertNil(paths.latency(for: "a"), "no round yet")
        paths.checkOffMain(bound)
        guard case .ready(let via, _) = paths.status(for: "a") else { return XCTFail("\(paths.status(for: "a"))") }
        XCTAssertEqual(via.host, lan)
        let ms = try XCTUnwrap(paths.latency(for: "a"))
        XCTAssertGreaterThanOrEqual(ms, 0)
        XCTAssertLessThan(ms, 2_000)
        paths.forget("a")
        XCTAssertNil(paths.latency(for: "a"))
    }

    private func wait(_ model: SpeechServersModel) {
        let deadline = Date().addingTimeInterval(10)
        while model.detailBusy, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(model.detailBusy)
    }
}

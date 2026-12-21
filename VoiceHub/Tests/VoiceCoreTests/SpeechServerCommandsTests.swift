import Foundation
import XCTest
import VoiceHubControl
@testable import VoiceCore

/// `voice-hub servers …` (#103): each command against a scratch settings
/// store, an in-memory key store (never the Keychain) and fake servers. The
/// commands run the pane's own code, so these check what the command adds:
/// how a server is named, the JSON, the refusals, and that a cancelled or
/// failed command leaves the list and the keys as they were and never shows
/// a key, a code or a link.
final class SpeechServerCommandsTests: XCTestCase {
    private let serverX = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private let serverY = "0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d"
    private let typedHost = "198.51.100.10"
    private let tailnet = "100.64.0.5"
    private let code = "K7QM2XFD"
    private let savedKey = "vhk_saved001_savedKeyOfAnEntryForTestsOnly012345"
    private let otherKey = "vhk_other080_secondServersSecret987654321"

    private var network: PathTestNetwork!
    /// Every bench the test started, so one replaced by the next is still
    /// checked and closed (#34); `PairBench.close` checks each.
    private var benches: [PairBench] = []
    private var forgotten: [String] = []
    private var browser: FakeServerBrowser?

    override func setUpWithError() throws {
        network = try PathTestNetwork()
        forgotten = []
        browser = nil
    }

    override func tearDown() {
        benches.forEach { $0.close() }
        benches = []
        network?.stop()
    }

    // MARK: Fixtures

    /// The bench keeps its preferences only in memory (`PairBench`'s
    /// default, `TestDefaults`, #29): these tests are about the commands, not
    /// about persistence, so a write the preferences daemon drops, or a flush
    /// it fails, on a loaded machine can't change their result. Each bench
    /// checks that nothing reached the platform's preferences when it
    /// closes, in the test or in `tearDown` (#34).
    private func start(_ servers: [SpeechServer] = [], keys: [String: String] = [:]) throws -> PairBench {
        let bench = try PairBench(network: network, servers: servers, keys: keys)
        benches.append(bench)
        return bench
    }

    private func commands(_ app: PairBench) -> SpeechServerCommands {
        let network = network!
        return SpeechServerCommands(
            store: app.store, keyStore: app.keyStore, dial: { network.dial($0, $1, $2) },
            environment: { network.currentEnvironment },
            makeService: { endpoint, key in
                network.dial(endpoint, key, SpeechServerPaths.dialLimits(ServerPath(host: endpoint.host, step: .localNetwork)))
            },
            makeBrowser: browser.map { fake in { fake } },
            forgetCounts: { [unowned self] in self.forgotten.append($0) },
            thisMacName: "my-macbook", makeID: { "paired-1" })
    }

    /// Server X at `hosts`, waiting for `code`, reporting the Tailscale address.
    @discardableResult
    private func serverWaiting(at hosts: [String], id: String? = nil) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: id ?? serverX, acceptedKey: nil)
        hub.pairingCode = code
        hub.reportedAddresses = [(tailnet, "tailscale")]
        for host in hosts { network.place(hub, at: host) }
        return hub
    }

    private func bound(_ id: String, name: String = "", host: String? = nil, serverID: String? = nil) -> SpeechServer {
        SpeechServer(id: id, name: name, addresses: [ServerAddressRecord(host: host ?? tailnet, network: .tailscale, source: .server)],
                     serverID: serverID ?? serverX, keyName: "my-macbook")
    }

    private func link(_ addresses: [String]? = nil) -> String {
        let server = VoiceAppState.ServerSelf(id: serverX, name: "speech-box", platform: "linux", version: nil)
        return PairingLink.make(code: "K7QM-2XFD", server: server, port: SpeechServer.defaultPort,
                                addresses: (addresses ?? [tailnet]).map { ($0, ClientNetworkKind.classify($0) ?? .lan) })
    }

    /// Runs `body` off the main thread, as the control commands run,
    /// expecting a `ControlError`.
    private func refusal(_ body: () throws -> JSONValue, file: StaticString = #filePath, line: UInt = #line) -> ControlError? {
        do {
            let result = try offMain(body)
            XCTFail("expected a refusal, got \(result.encodedString())", file: file, line: line)
            return nil
        } catch let error as ControlError {
            return error
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
            return nil
        }
    }

    /// Nothing secret in what a command printed or returned.
    private func assertNoSecrets(_ texts: [String], hub: FakeVoiceHub? = nil, file: StaticString = #filePath, line: UInt = #line) {
        var secrets = [code, "K7QM-2XFD", "k7qm", savedKey, otherKey, "vhk_", link()]
        if let hub { secrets.append(hub.pairedKey) }
        for text in texts {
            for secret in secrets {
                XCTAssertFalse(text.lowercased().contains(secret.lowercased()), "\(secret) in \(text)", file: file, line: line)
            }
        }
    }

    private func text(_ error: ControlError?) -> String {
        guard let error else { return "" }
        return [error.message, error.hint ?? "", error.details?.encodedString() ?? ""].joined(separator: "\n")
    }

    // MARK: list

    func testTheListShowsEveryServerInOrderWithoutItsKey() throws {
        var typed = SpeechServer(id: "typed-1", name: "Old box", host: typedHost)
        typed.reportedName = "old-box"
        let app = try start([bound("bound-1", name: "Studio"), typed], keys: ["bound-1": savedKey])
        let list = commands(app).list()
        XCTAssertEqual(list["speech_engine"], "servers")
        XCTAssertEqual(list["list_unreadable"], false)
        XCTAssertEqual(list["maximum"], .int(SpeechServerSettings.maximumServers))
        let servers = try XCTUnwrap(list["servers"]?.arrayValue)
        XCTAssertEqual(servers.count, 2)
        XCTAssertEqual(servers[0]["position"], 1)
        XCTAssertEqual(servers[0]["id"], "bound-1")
        XCTAssertEqual(servers[0]["display_name"], "Studio")
        XCTAssertEqual(servers[0]["bound"], true)
        XCTAssertEqual(servers[0]["server_id"], .string(serverX))
        XCTAssertEqual(servers[0]["key_name"], "my-macbook")
        XCTAssertEqual(servers[0]["has_key"], true)
        XCTAssertEqual(servers[0]["light"]?["state"], "not_checked")
        XCTAssertEqual(servers[0]["addresses"], [["host": .string(tailnet), "network": "tailscale", "source": "server",
                                                   "dns_name": nil, "removable": false]])
        XCTAssertEqual(servers[1]["position"], 2)
        XCTAssertEqual(servers[1]["reported_name"], "old-box")
        XCTAssertEqual(servers[1]["bound"], false)
        XCTAssertEqual(servers[1]["has_key"], false)
        XCTAssertEqual(servers[1]["light"]?["state"], "not_set_up", "no key: not set up")
        XCTAssertEqual(servers[1]["addresses"]?.arrayValue?.first?["source"], "typed")
        XCTAssertEqual(Set(servers[0].objectValue?.keys.map { $0 } ?? []),
                       ["position", "id", "name", "display_name", "reported_name", "port", "addresses", "bound", "server_id",
                        "key_name", "has_key", "damaged", "light"])
        assertNoSecrets([list.encodedString()])
    }

    func testAServerIsNamedByItsIdItsNameOrItsNumber() throws {
        let app = try start([bound("a-1", name: "Studio"), bound("b-2", name: "studio", serverID: serverY),
                             bound("c-3", name: "Kitchen", serverID: "11111111-2222-4333-8444-555555555555")])
        let commands = commands(app)
        let settings = app.store.load()
        XCTAssertEqual(try commands.resolve("c-3", in: settings).id, "c-3")
        XCTAssertEqual(try commands.resolve("  C-3 ", in: settings).id, "c-3", "ids are lower case")
        XCTAssertEqual(try commands.resolve("kitchen", in: settings).id, "c-3", "a name in any case")
        XCTAssertEqual(try commands.resolve("2", in: settings).id, "b-2", "a number in the list")
        let ambiguous = refusal { try commands.rename("STUDIO", to: "x") }
        XCTAssertEqual(ambiguous?.code, .invalidArgument, "two servers are called Studio: never a guess")
        XCTAssertEqual(ambiguous?.details?["ids"], ["a-1", "b-2"])
        for unknown in ["0", "4", "-1", "nope"] {
            XCTAssertEqual(refusal { try commands.check(unknown) }?.code, .notFound, unknown)
        }
        XCTAssertEqual(app.store.load(), settings, "nothing changed")
    }

    // MARK: add

    func testAddWithACodePairsTheServerKeepsItsKeyAndSelectsTheServers() throws {
        let hub = try serverWaiting(at: [typedHost, tailnet])
        let app = try start()
        try app.store.save(SpeechServerSettings(location: .thisMac))
        let result = try offMain { try commands(app).add(host: typedHost, port: nil, code: "k7qm-2xfd", name: "Studio", isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "added")
        XCTAssertEqual(result["speech_engine"], "servers", "as Connect does: speech runs on the servers")
        XCTAssertEqual(result["server"]?["id"], "paired-1")
        XCTAssertEqual(result["server"]?["name"], "Studio")
        XCTAssertEqual(result["server"]?["bound"], true)
        XCTAssertEqual(result["server"]?["has_key"], true)
        XCTAssertEqual(result["light"]?["state"], "ready", "checked right after, like the pane")
        XCTAssertEqual(result["light"]?["engines"], ["whisper": true, "kokoro": true, "piper": false])
        XCTAssertEqual(app.keys.keys, ["paired-1": hub.pairedKey], "the key went to the key store only")
        XCTAssertEqual(app.store.load().location, .servers)
        XCTAssertTrue(hub.log.contains("POST /pair"))
        assertNoSecrets([result.encodedString(), String(decoding: app.listBytes ?? Data(), as: UTF8.self)], hub: hub)
    }

    func testAddWithALinkSendsTheCodeOnlyToTheServerItNames() throws {
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        other.pairingCode = code
        network.place(other, at: "100.64.0.6")
        let hub = try serverWaiting(at: [tailnet])
        let app = try start()
        let result = try offMain { try commands(app).add(link: link(["100.64.0.6", tailnet]), name: "", isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "added")
        XCTAssertEqual(result["server"]?["server_id"], .string(serverX))
        XCTAssertEqual(result["server"]?["display_name"], "speech-box", "its own name until the user picks one")
        XCTAssertFalse(other.log.contains("POST /pair"), "another device never gets the code")
        XCTAssertTrue(hub.log.contains("POST /pair"))
        assertNoSecrets([result.encodedString()], hub: hub)
    }

    func testALinkThatCantBeUsedSendsNothingAndIsNeverRepeated() throws {
        let app = try start()
        let bad = "voicehub://pair?code=K7QM2XFD&id=nope&port=8788&a=100.64.0.5"
        let error = refusal { try commands(app).add(link: bad, name: "", isCancelled: { false }) }
        XCTAssertEqual(error?.code, .invalidArgument)
        XCTAssertTrue(network.dialledHosts().isEmpty, "nothing was dialled")
        assertNoSecrets([text(error)])
        XCTAssertTrue(app.store.load().servers.isEmpty)
    }

    func testAServerAlreadyInTheListIsNotSentTheCode() throws {
        let hub = try serverWaiting(at: [tailnet])
        let app = try start([bound("bound-1")], keys: ["bound-1": savedKey])
        let before = app.listBytes
        let error = refusal { try commands(app).add(link: link(), name: "", isCancelled: { false }) }
        XCTAssertEqual(error?.code, .failed)
        XCTAssertEqual(error?.details?["outcome"], "already_added")
        XCTAssertEqual(error?.details?["server"], "bound-1")
        XCTAssertTrue(error?.hint?.contains("servers pair-again bound-1") ?? false)
        XCTAssertFalse(hub.log.contains("POST /pair"), "the code still works: it was never sent")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertEqual(app.keys.keys, ["bound-1": savedKey])
    }

    func testAWrongCodeLeavesTheListAndKeysAsTheyWere() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let before = app.listBytes
        let error = refusal { try commands(app).add(host: typedHost, port: 8788, code: "AAAA-BBBB", name: "", isCancelled: { false }) }
        XCTAssertEqual(error?.code, .unauthorized, "exit 4: a credential that was refused")
        XCTAssertEqual(error?.details?["outcome"], "wrong_code")
        XCTAssertEqual(error?.details?["tries_left"], .int(PairingWindow.maximumWrongCodes - 1))
        XCTAssertEqual(app.listBytes, before)
        XCTAssertTrue(app.keys.keys.isEmpty)
        assertNoSecrets([text(error)], hub: hub)
        XCTAssertFalse(text(error).contains("AAAA"), "the typed code is never repeated")
    }

    func testACodeOfTheWrongShapeIsNotSent() throws {
        try serverWaiting(at: [typedHost])
        let app = try start()
        let error = refusal { try commands(app).add(host: typedHost, port: nil, code: "K7QM", name: "", isCancelled: { false }) }
        XCTAssertEqual(error?.code, .invalidArgument)
        XCTAssertTrue(network.dialledHosts().isEmpty)
        XCTAssertFalse(text(error).contains("K7QM"))
        XCTAssertEqual(refusal { try commands(app).add(host: "127.0.0.1", port: nil, code: code, name: "", isCancelled: { false }) }?.code,
                       .invalidArgument, "never this Mac")
        XCTAssertEqual(refusal { try commands(app).add(host: typedHost, port: 80, code: code, name: "", isCancelled: { false }) }?.code,
                       .invalidArgument)
    }

    func testCancelledBeforeTheCodeIsSentNothingIsSentOrSaved() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let before = app.listBytes
        let error = refusal { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { true }) }
        XCTAssertEqual(error?.details?["outcome"], "cancelled")
        XCTAssertFalse(hub.log.contains("POST /pair"))
        XCTAssertEqual(app.listBytes, before)
        XCTAssertTrue(app.keys.keys.isEmpty)
    }

    func testCancelledAfterTheCodeWasUsedKeepsNoKeyAndNamesTheKeyToRevoke() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let before = app.listBytes
        let error = refusal {
            try offMain { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { hub.log.contains("POST /pair") }) }
        }
        XCTAssertEqual(error?.details?["outcome"], "abandoned")
        XCTAssertEqual(error?.details?["key_name"], "my-macbook")
        XCTAssertTrue(error?.hint?.contains("voice-hub --yes keys revoke my-macbook") ?? false)
        XCTAssertEqual(app.listBytes, before, "nothing added")
        XCTAssertTrue(app.keys.keys.isEmpty, "no key kept")
        assertNoSecrets([text(error)], hub: hub)
    }

    func testAKeychainThatRefusesTheKeyAddsNothing() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let before = app.listBytes
        app.keys.failure = .keychain(status: -25308)
        let error = refusal { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { false }) }
        app.keys.failure = nil
        XCTAssertEqual(error?.details?["outcome"], "not_saved")
        XCTAssertTrue(error?.hint?.contains("keys revoke my-macbook") ?? false, "the key made there is named")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertTrue(app.keys.keys.isEmpty)
        assertNoSecrets([text(error)], hub: hub)
    }

    func testAListThatCantBeSavedAddsNothingAndKeepsNoKey() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let before = app.store.load()
        app.defaults.refuseList = true
        let error = refusal { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { false }) }
        app.defaults.refuseList = false
        XCTAssertEqual(error?.details?["outcome"], "not_saved")
        XCTAssertEqual(app.store.load(), before)
        XCTAssertTrue(app.keys.keys.isEmpty, "the key is not left behind")
        assertNoSecrets([text(error)], hub: hub)
    }

    func testAddWithAKeySavesItAsThePaneDoesThenChecks() throws {
        let hub = try FakeVoiceHub(id: nil, acceptedKey: otherKey) // an older server: no pairing codes
        network.place(hub, at: typedHost)
        let app = try start()
        let result = try offMain { try commands(app).add(host: typedHost, port: 8788, key: "  \(otherKey)\n", name: "Old box") }
        XCTAssertEqual(result["outcome"], "added")
        XCTAssertEqual(result["server"]?["name"], "Old box")
        XCTAssertEqual(result["server"]?["bound"], false)
        XCTAssertEqual(result["light"]?["state"], "ready")
        let id = try XCTUnwrap(result["server"]?["id"]?.stringValue)
        XCTAssertEqual(app.keys.keys, [id: otherKey])
        assertNoSecrets([result.encodedString()])

        let bad = refusal { try commands(app).add(host: typedHost, port: nil, key: "not a key", name: "") }
        XCTAssertEqual(bad?.code, .invalidArgument)
        XCTAssertFalse(text(bad).contains("not a key"))
        XCTAssertEqual(app.store.load().servers.count, 1)
    }

    func testAnOlderServerSaysToUseAKey() throws {
        let hub = try FakeVoiceHub(id: nil, acceptedKey: nil)
        network.place(hub, at: typedHost)
        let app = try start()
        let error = refusal { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { false }) }
        XCTAssertEqual(error?.code, .unavailable)
        XCTAssertEqual(error?.details?["outcome"], "older_server")
        XCTAssertTrue(error?.hint?.contains("--key-file") ?? false)
        XCTAssertFalse(hub.log.contains("POST /pair"))
    }

    // MARK: pair again

    func testPairAgainReplacesOnlyThatServersKey() throws {
        let hub = try serverWaiting(at: [tailnet])
        let app = try start([bound("bound-1"), SpeechServer(id: "other-1", host: typedHost)],
                            keys: ["bound-1": savedKey, "other-1": otherKey])
        let result = try offMain { try commands(app).pairAgain("1", code: code, isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "paired_again")
        XCTAssertEqual(result["server"]?["id"], "bound-1")
        XCTAssertEqual(app.keys.savedKey(of: "bound-1", in: app.store), hub.pairedKey, "in a new item, which the entry now names")
        XCTAssertEqual(app.keys.items(of: "bound-1").count, 1, "the old item is deleted after the switch")
        XCTAssertEqual(app.keys.keys.count, 2)
        XCTAssertEqual(app.keys.keys["other-1"], otherKey)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["bound-1", "other-1"], "nothing added")
        assertNoSecrets([result.encodedString()], hub: hub)
    }

    func testPairAgainWithAKeyKeepsNameAndAddress() throws {
        let hub = try FakeVoiceHub(id: nil, acceptedKey: otherKey)
        network.place(hub, at: typedHost)
        let app = try start([SpeechServer(id: "old-1", name: "Old box", host: typedHost, port: 8788)], keys: ["old-1": savedKey])
        let result = try offMain { try commands(app).pairAgain("Old box", key: otherKey) }
        XCTAssertEqual(result["outcome"], "paired_again")
        XCTAssertEqual(result["light"]?["state"], "ready")
        XCTAssertEqual(app.keys.savedKey(of: "old-1", in: app.store), otherKey)
        XCTAssertEqual(app.keys.keys.count, 1, "the old item is deleted after the switch")
        let saved = try XCTUnwrap(app.store.load().server(id: "old-1"))
        XCTAssertEqual(saved.name, "Old box")
        XCTAssertEqual(saved.host, typedHost)
        assertNoSecrets([result.encodedString()])
    }

    // MARK: The key's name travels with its item (PR #105 review pass 5, finding 2)

    /// Bound server X at the Tailscale address, accepting only `key`, whose
    /// `/server/info` names that key `keyName`.
    @discardableResult
    private func serverAccepting(_ key: String, named keyName: String?) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: key)
        hub.reportedAddresses = [(tailnet, "tailscale")]
        hub.infoKeyName = keyName
        network.place(hub, at: tailnet)
        return hub
    }

    private func bound(_ id: String, keyName: String) -> SpeechServer {
        var server = bound(id)
        server.keyName = keyName
        return server
    }

    /// The reviewer's case: the saved key is `desktop-old`, the new key file
    /// holds another named key. The check of the new key gives its name;
    /// Remove then names that key, never the replaced one.
    func testPairAgainWithADifferentlyNamedKeyThenRemoveNamesTheNewKey() throws {
        try serverAccepting(otherKey, named: "laptop-new")
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let replaced = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        XCTAssertEqual(replaced["light"]?["state"], "ready")
        XCTAssertEqual(replaced["server"]?["key_name"], "laptop-new", "the name the server gives the new key")
        XCTAssertEqual(app.store.load().server(id: "a-1")?.keyName, "laptop-new")
        let removed = try offMain { try commands(app).remove("a-1") }
        XCTAssertEqual(removed["key_name"], "laptop-new")
        XCTAssertFalse(replaced.encodedString().contains("desktop-old"), replaced.encodedString())
        XCTAssertFalse(removed.encodedString().contains("desktop-old"), removed.encodedString())
        assertNoSecrets([replaced.encodedString(), removed.encodedString()])
    }

    /// A check that can't say the new key's name (the server gives none):
    /// unknown, `key_name: null`, and Remove names no key at all.
    func testPairAgainWithAKeyTheServerDoesNotNameLeavesTheNameUnknown() throws {
        try serverAccepting(otherKey, named: nil)
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let replaced = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        XCTAssertEqual(replaced["light"]?["state"], "ready")
        XCTAssertEqual(replaced["server"]?["key_name"], .null, "unknown, never the replaced key's name")
        XCTAssertNil(app.store.load().server(id: "a-1")?.keyName)
        let removed = try offMain { try commands(app).remove("a-1") }
        XCTAssertEqual(removed["key_name"], .null)
        XCTAssertFalse(removed.encodedString().contains("desktop-old"))
        XCTAssertFalse(removed.encodedString().contains("my-macbook"), "no guess either")
    }

    /// The same check that can't reach the server: still unknown.
    func testPairAgainWithAKeyWhoseCheckGetsNoAnswerLeavesTheNameUnknown() throws {
        let hub = try serverAccepting(otherKey, named: "laptop-new")
        hub.up = false
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let replaced = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        XCTAssertEqual(replaced["outcome"], "paired_again")
        XCTAssertEqual(replaced["server"]?["key_name"], .null)
        XCTAssertEqual(app.keys.savedKey(of: "a-1", in: app.store), otherKey)
        XCTAssertEqual(try offMain { try commands(app).remove("a-1") }["key_name"], .null)
    }

    /// Control: a new key of the same name keeps that name.
    func testPairAgainWithTheSameNamedKeyKeepsThatName() throws {
        try serverAccepting(otherKey, named: "my-macbook")
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let replaced = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        XCTAssertEqual(replaced["server"]?["key_name"], "my-macbook")
        XCTAssertEqual(try offMain { try commands(app).remove("a-1") }["key_name"], "my-macbook")
    }

    /// A rename that lands while the new key is being checked is kept: the
    /// check's write is made on the list as saved then.
    func testARenameDuringTheCheckIsKeptAndTheNewKeysNameStillSaved() throws {
        let hub = try serverAccepting(otherKey, named: "laptop-new")
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let store = app.store, keys = app.keyStore
        hub.whileAnsweringInfo = {
            _ = SpeechServerWriter.owner(of: store).perform(keys: keys) { SpeechServerEdits().rename("a-1", to: "Studio", in: $0) }
        }
        _ = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        let saved = try XCTUnwrap(app.store.load().server(id: "a-1"))
        XCTAssertEqual(saved.name, "Studio", "the newer edit is never overwritten")
        XCTAssertEqual(saved.keyName, "laptop-new")
    }

    /// Compare-and-set: a key replaced again while the first new key is
    /// being checked never gets the first one's name.
    func testAKeyReplacedAgainDuringTheCheckNeverGetsTheCheckedKeysName() throws {
        let thirdKey = "vhk_third003_aThirdKeyMadeWhileTheCheckRan0123"
        let hub = try serverAccepting(otherKey, named: "laptop-new")
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let store = app.store, keys = app.keyStore
        hub.whileAnsweringInfo = {
            _ = SpeechServerWriter.owner(of: store).perform(keys: keys) { SpeechServerEdits().replaceKey("a-1", with: thirdKey, in: $0) }
        }
        _ = try offMain { try commands(app).pairAgain("a-1", key: otherKey) }
        let saved = try XCTUnwrap(app.store.load().server(id: "a-1"))
        XCTAssertEqual(app.keys.savedKey(of: "a-1", in: app.store), thirdKey, "the newer key stays")
        XCTAssertNil(saved.keyName, "unknown: the name the check heard is the replaced key's")
        XCTAssertEqual(try offMain { try commands(app).remove("a-1") }["key_name"], .null)
    }

    /// Pair again with a code: the name is what `/server/info` gives the new
    /// key, or unknown; never the replaced key's.
    func testPairAgainWithACodeWhoseKeyTheServerDoesNotNameLeavesTheNameUnknown() throws {
        let hub = try serverWaiting(at: [tailnet])
        hub.infoKeyName = nil
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let result = try offMain { try commands(app).pairAgain("a-1", code: code, isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "paired_again")
        XCTAssertNil(app.store.load().server(id: "a-1")?.keyName)
        XCTAssertEqual(try offMain { try commands(app).remove("a-1") }["key_name"], .null)
    }

    func testPairAgainWithACodeSavesTheNameTheServerGivesTheNewKey() throws {
        let hub = try serverWaiting(at: [tailnet])
        hub.infoKeyName = "laptop-new"
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        _ = try offMain { try commands(app).pairAgain("a-1", code: code, isCancelled: { false }) }
        XCTAssertEqual(app.store.load().server(id: "a-1")?.keyName, "laptop-new")
        XCTAssertEqual(try offMain { try commands(app).remove("a-1") }["key_name"], "laptop-new")
    }

    /// Remove of a server whose key's name was never known (an older,
    /// unbound server) names no key: no guess.
    func testRemoveOfAServerWhoseKeyNameIsUnknownNamesNoKey() throws {
        let app = try start([SpeechServer(id: "old-1", host: typedHost)], keys: ["old-1": savedKey])
        let removed = try offMain { try commands(app).remove("old-1") }
        XCTAssertEqual(removed["key_name"], .null)
        XCTAssertEqual(removed["key_deleted"], true)
    }

    // MARK: rename, move, addresses

    func testRenameAndMoveChangeOnlyWhatTheySay() throws {
        var first = bound("a-1", name: "Studio")
        first.reportedName = "speech-box"
        let app = try start([first, SpeechServer(id: "b-2", name: "Kitchen", host: typedHost)])
        let commands = commands(app)
        let renamed = try offMain { try commands.rename("Studio", to: "  Kitchen ") }
        XCTAssertEqual(renamed["server"]?["name"], "Kitchen")
        XCTAssertEqual(renamed["duplicate_of"], "Kitchen", "two servers may share a name (D3); it is said")
        XCTAssertEqual(try offMain { try commands.rename("a-1", to: "") }["server"]?["display_name"], "speech-box", "back to its own name")
        let tooLong = refusal { try commands.rename("a-1", to: String(repeating: "x", count: SpeechServer.maximumNameLength + 1)) }
        XCTAssertEqual(tooLong?.code, .invalidArgument)
        XCTAssertEqual(app.store.load().server(id: "a-1")?.name, "")

        let moved = try offMain { try commands.move("Kitchen", up: true) }
        XCTAssertEqual(moved["moved"], true)
        XCTAssertEqual(moved["server"]?["position"], 1)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2", "a-1"])
        XCTAssertEqual(try offMain { try commands.move("1", up: true) }["moved"], false, "already first: nothing to do")
        XCTAssertEqual(try offMain { try commands.move("2", up: false) }["moved"], false)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2", "a-1"])
    }

    func testOnlyATypedAddressIsRemovedAndNeverTheLastOne() throws {
        var server = bound("a-1")
        server.addresses.append(ServerAddressRecord(host: typedHost, network: .lan, source: .typed))
        let app = try start([server, SpeechServer(id: "b-2", host: "198.51.100.20")])
        let commands = commands(app)
        XCTAssertEqual(refusal { try commands.removeAddress("a-1", host: tailnet) }?.code, .notFound, "learned: not by hand")
        XCTAssertEqual(refusal { try commands.removeAddress("b-2", host: "198.51.100.20") }?.code, .invalidArgument, "the last one stays")
        XCTAssertEqual(refusal { try commands.removeAddress("a-1", host: "studio.local") }?.code, .invalidArgument)
        let result = try offMain { try commands.removeAddress("a-1", host: " \(typedHost) ") }
        XCTAssertEqual(result["server"]?["addresses"]?.arrayValue?.count, 1)
        XCTAssertEqual(app.store.load().server(id: "a-1")?.addresses.map(\.host), [tailnet])
    }

    func testAnAddressJoinsOnlyWhenItAnswersAsThatServer() throws {
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: savedKey)
        hub.reportedAddresses = [(tailnet, "tailscale")]
        network.place(hub, at: tailnet)
        network.place(hub, at: "100.64.0.9")
        let stranger = try FakeVoiceHub(id: serverY, acceptedKey: savedKey)
        network.place(stranger, at: "100.64.0.10")
        let app = try start([bound("a-1"), SpeechServer(id: "old-1", host: typedHost)], keys: ["a-1": savedKey, "old-1": otherKey])
        let commands = commands(app)
        let before = app.listBytes
        let refused = refusal { try commands.addAddress("a-1", host: "100.64.0.10") }
        XCTAssertEqual(refused?.details?["reason"], "other_device")
        XCTAssertTrue(stranger.keyed.isEmpty, "another device never sees the key")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertEqual(refusal { try commands.addAddress("old-1", host: "100.64.0.9") }?.code, .failed, "an unbound server can't prove another address")
        let joined = try offMain { try commands.addAddress("a-1", host: "100.64.0.9") }
        XCTAssertTrue(joined["server"]?["addresses"]?.arrayValue?.contains { $0["host"] == "100.64.0.9" } ?? false)
        assertNoSecrets([joined.encodedString(), text(refused)])
    }

    // MARK: remove, keys, reset

    func testRemoveDeletesTheKeyAndForgetsTheCounts() throws {
        let app = try start([bound("a-1", name: "Studio"), SpeechServer(id: "b-2", host: typedHost)],
                            keys: ["a-1": savedKey, "b-2": otherKey])
        let result = try offMain { try commands(app).remove("Studio") }
        XCTAssertEqual(result["removed"]?["id"], "a-1")
        XCTAssertEqual(result["removed"]?["has_key"], false)
        XCTAssertEqual(result["key_name"], "my-macbook", "the key to revoke on the server")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2"])
        XCTAssertEqual(app.keys.keys, ["b-2": otherKey])
        XCTAssertEqual(forgotten, ["a-1"])
        assertNoSecrets([result.encodedString()])
    }

    /// Switch, then delete-old: the list stops naming the key first, so a
    /// Keychain that won't delete leaves only an item nothing uses, which the
    /// next change deletes.
    func testAKeychainThatWontDeleteStillRemovesAndTheNextChangeDeletesTheKey() throws {
        let app = try start([bound("a-1"), SpeechServer(id: "b-2", host: typedHost)], keys: ["a-1": savedKey, "b-2": otherKey])
        var logged: [String] = []
        SpeechServerWriter.owner(of: app.store).log = { logged.append($0) }
        app.keys.failure = .keychain(status: -25293)
        let result = try offMain { try commands(app).remove("a-1") }
        app.keys.failure = nil
        XCTAssertEqual(result["removed"]?["id"], "a-1")
        XCTAssertEqual(result["key_deleted"], false)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2"])
        XCTAssertEqual(forgotten, ["a-1"])
        XCTAssertEqual(app.keys.keys["a-1"], savedKey, "left behind, used by nothing")

        _ = try offMain { try commands(app).rename("b-2", to: "Old box") }
        XCTAssertNil(app.keys.keys["a-1"], "the next change deletes it")
        XCTAssertEqual(app.keys.keys, ["b-2": otherKey])
        XCTAssertNil(app.defaults.object(forKey: SpeechServerWriter.itemsToCheckKey), "nothing is left to check")
        XCTAssertEqual(logged.filter { $0.contains("deleted a Keychain item") }.count, 1, "one line")
        assertNoSecrets(logged)
    }

    func testRemoveKeyKeepsTheServerListed() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let result = try offMain { try commands(app).removeKey("a-1") }
        XCTAssertEqual(result["server"]?["has_key"], false)
        XCTAssertEqual(result["server"]?["light"]?["state"], "not_set_up")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a-1"])
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertEqual(result["key_name"], "my-macbook")
        XCTAssertEqual(result["key_deleted"], true)
    }

    // MARK: The reply is what the writer did (PR #105 review pass 6)

    /// Runs the main queue until `semaphore` is signalled (an operation may
    /// hand work to the main queue while the test waits for it).
    private func wait(_ semaphore: DispatchSemaphore, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while semaphore.wait(timeout: .now()) == .timedOut {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
    }

    /// Finding 1's schedule: entry `a-1`'s key is named `desktop-old`. A key
    /// replacement (`replace`, run by the list's owner) is held in its
    /// Keychain save; meanwhile `command` (Remove or Remove key) reads the
    /// list and queues behind it; then the save goes on. Returns the
    /// replacement's result and the command's reply.
    ///
    /// `daemonLosesTheReplacement` (#29): right after the replacement writes
    /// the list, the platform's preferences for this suite (another object
    /// over the same name, not the bench's) lose it again, before the write
    /// is read back and checked.
    private func raceBehindAKeyReplacement(
        _ replace: @escaping (SpeechServerWriter.Transaction, SpeechServer?) -> SpeechServerEdits.KeySave,
        then command: @escaping (SpeechServerCommands) throws -> JSONValue,
        daemonLosesTheReplacement: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) throws -> (SpeechServerEdits.KeySave?, JSONValue?, PairBench) {
        let app = try start([bound("a-1", keyName: "desktop-old")], keys: ["a-1": savedKey])
        let platform = ThrowawayDefaults.open(app.suite)
        let drop = DropOnce()
        // The first list write from here on is the replacement's: the
        // command only reads the list while the replacement is held.
        if daemonLosesTheReplacement { drop.arm(afterListWrites: app.defaults.listWrites) }
        let hook = HookedKeyStore(app.keys)
        app.hook = hook
        let saving = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        hook.onSave = {
            saving.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let read = DispatchSemaphore(value: 0)
        let marker = "vh105r7.command"
        app.defaults.onListRead = { [weak defaults = app.defaults] in
            if Thread.current.threadDictionary[marker] != nil { read.signal() }
            guard let defaults, drop.fires(listWrites: defaults.listWrites) else { return }
            platform.removeObject(forKey: SpeechServerSettingsStore.serversKey)
        }
        let store = app.store, keys = app.keyStore, commands = commands(app)
        let lock = NSLock()
        var replaced: SpeechServerEdits.KeySave?
        var reply: JSONValue?
        var failure: Error?
        let edited = DispatchSemaphore(value: 0), answered = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let entry = store.load().server(id: "a-1")
            let result = SpeechServerWriter.owner(of: store).perform(keys: keys) { replace($0, entry) }
            lock.lock(); replaced = result; lock.unlock()
            edited.signal()
        }
        wait(saving, "the replacement's Keychain save")
        DispatchQueue.global().async {
            Thread.current.threadDictionary[marker] = true
            defer { Thread.current.threadDictionary[marker] = nil }
            do {
                let value = try command(commands)
                lock.lock(); reply = value; lock.unlock()
            } catch {
                lock.lock(); failure = error; lock.unlock()
            }
            answered.signal()
        }
        // The command has read the list (entry `a-1` with `desktop-old`)
        // and goes on to wait for the owner, which is busy with the save.
        wait(read, "the command's read of the list")
        Thread.sleep(forTimeInterval: 0.2)
        release.signal()
        wait(edited, "the replacement")
        wait(answered, "the command")
        app.defaults.onListRead = nil
        app.hook = nil
        XCTAssertEqual(drop.fired, daemonLosesTheReplacement, "the replacement's write was read back", file: file, line: line)
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.serversKey),
                     "nothing of this test goes through the preferences daemon", file: file, line: line)
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return (replaced, reply, app)
    }

    /// Finding 1: a Remove queued behind an Edit → Key replacement removes
    /// the new key's entry and says so: the row as removed and its key's
    /// name are the replacement's (unknown until a check says it), never the
    /// replaced key's `desktop-old`.
    func testARemoveQueuedBehindAKeyReplacementReportsTheEntryAsRemoved() throws {
        try assertRemoveQueuedBehindAKeyReplacement()
    }

    /// #29: the same, while the preferences daemon loses the replacement's
    /// list right after it is written (see the Remove key case below).
    func testARemoveQueuedBehindAKeyReplacementWhateverThePreferencesDaemonKeeps() throws {
        try assertRemoveQueuedBehindAKeyReplacement(daemonLosesTheReplacement: true)
    }

    private func assertRemoveQueuedBehindAKeyReplacement(daemonLosesTheReplacement: Bool = false) throws {
        let host = tailnet
        let form = ServerForm(name: "", host: host, port: "8788", key: otherKey)
        let (replaced, reply, app) = try raceBehindAKeyReplacement({ tx, entry in
            SpeechServerEdits().save(form, editing: entry, hasSavedKey: true, in: tx)
        }, then: { try $0.remove("a-1") }, daemonLosesTheReplacement: daemonLosesTheReplacement)
        guard case .saved(let replacement, _)? = replaced else { return XCTFail("\(String(describing: replaced))") }
        XCTAssertNil(replacement.keyName, "the replacement's key name is unknown")
        let removed = try XCTUnwrap(reply)
        XCTAssertEqual(removed["removed"]?["id"], "a-1")
        XCTAssertEqual(removed["removed"]?["key_name"], .null, "the row as removed: the replacement's")
        XCTAssertEqual(removed["key_name"], .null, "unknown: no revoke command names a key")
        XCTAssertFalse(removed.encodedString().contains("desktop-old"), removed.encodedString())
        XCTAssertEqual(removed["key_deleted"], true)
        XCTAssertEqual(app.store.load().servers, [])
        XCTAssertEqual(app.keys.items(of: "a-1"), [:], "the replacement's item is the one deleted")
        assertNoSecrets([removed.encodedString()])
    }

    /// Finding 1, Remove key: queued behind a `pair-again --key-file`
    /// replacement, its reply names the entry as it was when its key was
    /// deleted: no `desktop-old`.
    func testARemoveKeyQueuedBehindAKeyReplacementReportsTheEntryAsItWasThen() throws {
        try assertRemoveKeyQueuedBehindAKeyReplacement()
    }

    /// #29: in CI the replacement this Remove key queues behind once ended
    /// in `listNotSaved`, as when the preferences daemon doesn't keep the
    /// list just written (its read-back fails and the commit is undone). The
    /// class's preferences live only in memory, so a daemon that loses that
    /// list can't change the result.
    func testARemoveKeyQueuedBehindAKeyReplacementWhateverThePreferencesDaemonKeeps() throws {
        try assertRemoveKeyQueuedBehindAKeyReplacement(daemonLosesTheReplacement: true)
    }

    private func assertRemoveKeyQueuedBehindAKeyReplacement(daemonLosesTheReplacement: Bool = false) throws {
        let key = otherKey
        let (replaced, reply, app) = try raceBehindAKeyReplacement({ tx, _ in
            SpeechServerEdits().replaceKey("a-1", with: key, in: tx)
        }, then: { try $0.removeKey("a-1") }, daemonLosesTheReplacement: daemonLosesTheReplacement)
        guard case .saved? = replaced else { return XCTFail("\(String(describing: replaced))") }
        let result = try XCTUnwrap(reply)
        XCTAssertEqual(result["server"]?["id"], "a-1")
        XCTAssertEqual(result["server"]?["key_name"], .null)
        XCTAssertEqual(result["server"]?["has_key"], false)
        XCTAssertEqual(result["key_name"], .null)
        XCTAssertFalse(result.encodedString().contains("desktop-old"), result.encodedString())
        XCTAssertEqual(result["key_deleted"], true)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a-1"], "the server stays listed")
        XCTAssertEqual(app.keys.items(of: "a-1"), [:])
    }

    /// What the record of items to check names now, decoded.
    private func recorded(_ app: PairBench) -> JSONValue? {
        app.defaults.data(forKey: SpeechServerWriter.itemsToCheckKey).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    /// The same key saved again through Edit → Key or `pair-again
    /// --key-file`, and the Keychain refuses to delete the entry's former
    /// item (`a-1`): it stays recorded and still holds the key.
    private func resaveTheSameKeyKeepingTheFormerItem(_ app: PairBench, viaForm: Bool,
                                                       file: StaticString = #filePath, line: UInt = #line) throws -> String {
        app.keys.refuseDelete("a-1")
        if viaForm {
            let form = ServerForm(name: "", host: tailnet, port: "8788", key: savedKey)
            let store = app.store, keys = app.keyStore
            let entry = store.load().server(id: "a-1")
            let result = offMain { SpeechServerWriter.owner(of: store).perform(keys: keys) {
                SpeechServerEdits().save(form, editing: entry, hasSavedKey: true, in: $0)
            } }
            guard case .saved = result else { XCTFail("\(result)", file: file, line: line); return "" }
        } else {
            _ = try offMain { try commands(app).pairAgain("a-1", key: savedKey) }
        }
        let current = try XCTUnwrap(app.store.load().server(id: "a-1")?.keyAccount, file: file, line: line)
        XCTAssertNotEqual(current, "a-1", "a new item", file: file, line: line)
        XCTAssertEqual(app.keys.keys["a-1"], savedKey, "the former item is kept", file: file, line: line)
        XCTAssertEqual(recorded(app), ["a-1"], "and recorded for the next change", file: file, line: line)
        return current
    }

    /// Finding 2: Remove after that, while the Keychain still refuses the
    /// former item and deletes the current one: never `key_deleted: true`,
    /// the former item stays recorded, and the CLI says the key may still be
    /// in the Keychain.
    func testRemoveNeverSaysDeletedWhileAnEarlierItemOfTheServerIsKept() throws {
        for viaForm in [false, true] {
            let app = try start([bound("a-1")], keys: ["a-1": savedKey])
            let current = try resaveTheSameKeyKeepingTheFormerItem(app, viaForm: viaForm)
            let removed = try offMain { try commands(app).remove("a-1") }
            XCTAssertEqual(removed["key_deleted"], false, "viaForm \(viaForm): a copy of the key is still there")
            XCTAssertEqual(app.store.load().servers, [])
            XCTAssertNil(app.keys.keys[current], "the current item is deleted")
            XCTAssertEqual(app.keys.keys["a-1"], savedKey)
            XCTAssertEqual(recorded(app), ["a-1"], "still recorded: the next change deletes it")
            app.close()
        }
    }

    /// #34: a bench closed before `tearDown`, as each one in the test above,
    /// is checked as it closes. Here the platform's preferences get the list
    /// the bench wrote, as if the bench had gone back to them: closing it
    /// early reports that key, and the suite is still removed.
    func testABenchClosedEarlyReportsAWriteThatReachedThePlatform() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        XCTAssertEqual(app.defaults.keysOnThePlatform, [], "the bench wrote only to memory")
        var reported: [String] = []
        app.defaults.reportPlatformWrite = { reported.append($0) }
        ThrowawayDefaults.open(app.suite).set(try XCTUnwrap(app.listBytes), forKey: SpeechServerSettingsStore.serversKey)
        app.close()
        XCTAssertEqual(reported, [SpeechServerSettingsStore.serversKey])
        XCTAssertTrue(ThrowawayDefaults.isRemoved(app.suite))
    }

    /// Finding 2's record, as the writer puts it together: every item
    /// recorded for the server, with its outcome.
    func testTheRemovalRecordNamesEveryItemOfTheServerWithItsOutcome() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let current = try resaveTheSameKeyKeepingTheFormerItem(app, viaForm: false)
        let store = app.store, keys = app.keyStore
        let result = offMain { SpeechServerWriter.owner(of: store).perform(keys: keys) { SpeechServerEdits().remove("a-1", in: $0) } }
        guard case .removed(_, let record) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(record.entry.keyAccount, current)
        XCTAssertEqual(record.position, 1)
        XCTAssertEqual(record.items, [.item(current): .deleted, .item("a-1"): .refused])
        XCTAssertFalse(record.keyDeleted)
    }

    /// Control: once the Keychain lets the former item go, the sweep before
    /// the Remove deletes it (`absent` by the removal) and Remove reports
    /// the key deleted, with nothing left.
    func testRemoveSaysDeletedOnceTheEarlierItemIsGone() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let current = try resaveTheSameKeyKeepingTheFormerItem(app, viaForm: false)
        app.keys.allowDelete("a-1")
        let store = app.store, keys = app.keyStore
        let result = offMain { SpeechServerWriter.owner(of: store).perform(keys: keys) { SpeechServerEdits().remove("a-1", in: $0) } }
        guard case .removed(_, let record) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(record.items, [.item(current): .deleted, .item("a-1"): .absent])
        XCTAssertTrue(record.keyDeleted)
        XCTAssertEqual(app.keys.items(of: "a-1"), [:])
        XCTAssertNil(recorded(app))

        // The command, the same way.
        let other = try start([bound("a-1")], keys: ["a-1": savedKey])
        _ = try resaveTheSameKeyKeepingTheFormerItem(other, viaForm: true)
        other.keys.allowDelete("a-1")
        let removed = try offMain { try commands(other).remove("a-1") }
        XCTAssertEqual(removed["key_deleted"], true)
        XCTAssertEqual(other.keys.items(of: "a-1"), [:])
        XCTAssertNil(recorded(other))
        app.close()
    }

    /// Remove key the same way: the entry's item goes, but a kept earlier
    /// item is said (`key_deleted: false`); once it goes, true.
    func testRemoveKeySaysWhenAnEarlierItemOfTheServerIsKept() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let current = try resaveTheSameKeyKeepingTheFormerItem(app, viaForm: false)
        let kept = try offMain { try commands(app).removeKey("a-1") }
        XCTAssertEqual(kept["key_deleted"], false)
        XCTAssertNil(app.keys.keys[current])
        XCTAssertEqual(app.keys.keys["a-1"], savedKey)
        XCTAssertEqual(recorded(app), ["a-1"])
        app.keys.allowDelete("a-1")
        let gone = try offMain { try commands(app).removeKey("a-1") }
        XCTAssertEqual(gone["key_deleted"], true)
        XCTAssertEqual(app.keys.items(of: "a-1"), [:])
        XCTAssertNil(recorded(app))
    }

    func testAnUnreadableListIsNeverChangedUntilReset() throws {
        let app = try start()
        let foreign = Data(#"[{"id":"x","name":"","host":"198.51.100.10","port":8788,"colour":"blue"}]"#.utf8)
        app.defaults.set(foreign, forKey: SpeechServerSettingsStore.serversKey)
        XCTAssertTrue(app.store.savedListUnreadable)
        let commands = commands(app)
        let list = commands.list()
        XCTAssertEqual(list["list_unreadable"], true)
        XCTAssertEqual(list["servers"], [])
        let attempts: [() throws -> JSONValue] = [
            { try commands.add(host: self.typedHost, port: nil, code: self.code, name: "", isCancelled: { false }) },
            { try commands.add(link: self.link(), name: "", isCancelled: { false }) },
            { try commands.add(host: self.typedHost, port: nil, key: self.otherKey, name: "") },
            { try commands.rename("1", to: "x") }, { try commands.move("1", up: false) },
            { try commands.remove("x") }, { try commands.removeKey("x") }, { try commands.check("x") },
            { try commands.addAddress("x", host: self.tailnet) }, { try commands.removeAddress("x", host: self.typedHost) },
            { try commands.pairAgain("x", code: self.code, isCancelled: { false }) },
        ]
        for attempt in attempts {
            let error = refusal(attempt)
            XCTAssertEqual(error?.details?["list_unreadable"], true)
            XCTAssertTrue(error?.hint?.contains("voice-hub --yes servers reset") ?? false)
        }
        XCTAssertEqual(app.listBytes, foreign, "kept exactly as it was")
        XCTAssertTrue(network.dialledHosts().isEmpty, "nothing was sent")
        let reset = try offMain { try commands.reset() }
        XCTAssertEqual(reset["list_unreadable"], false)
        XCTAssertEqual(reset["servers"], [])
        XCTAssertEqual(reset["speech_engine"], "this_mac")
        XCTAssertEqual(refusal { try commands.reset() }?.code, .failed, "a readable list is never reset")
    }

    // MARK: A found server keeps its identity (review pass 1, finding 1)

    func testAFoundServerGetsTheCodeOnlyWhileItStillAnswersThere() throws {
        // `servers found` listed X at typedHost; now Y answers there.
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        other.pairingCode = code
        network.place(other, at: typedHost)
        let app = try start()
        let before = app.listBytes
        let error = refusal {
            try offMain { try commands(app).add(host: typedHost, port: nil, code: code, name: "", serverID: serverX.uppercased(), isCancelled: { false }) }
        }
        XCTAssertEqual(error?.details?["outcome"], "refused")
        XCTAssertEqual(error?.details?["reason"], "other_device")
        XCTAssertFalse(other.log.contains("POST /pair"), "another device never gets the code")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertTrue(app.keys.keys.isEmpty)
        assertNoSecrets([text(error)], hub: other)

        // A typed address without an id is the typed-address control: whoever answers gets the code.
        let typed = try offMain { try commands(app).add(host: typedHost, port: nil, code: code, name: "", isCancelled: { false }) }
        XCTAssertEqual(typed["server"]?["server_id"], .string(serverY))
        XCTAssertTrue(other.log.contains("POST /pair"))
    }

    func testAFoundServerThatStillAnswersThereIsAdded() throws {
        let hub = try serverWaiting(at: [typedHost])
        let app = try start()
        let result = try offMain { try commands(app).add(host: typedHost, port: nil, code: code, name: "", serverID: serverX, isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "added")
        XCTAssertEqual(result["server"]?["server_id"], .string(serverX))
        XCTAssertTrue(hub.log.contains("POST /pair"))
        assertNoSecrets([result.encodedString()], hub: hub)
    }

    func testAnIdThatIsNotAServerIdNeverMeansAnyServer() throws {
        try serverWaiting(at: [typedHost])
        let app = try start()
        for bad in ["nope", "", "6f1c2a3b", "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b-extra"] {
            let error = refusal { try commands(app).add(host: typedHost, port: nil, code: code, name: "", serverID: bad, isCancelled: { false }) }
            XCTAssertEqual(error?.code, .invalidArgument, "\"\(bad)\"")
            XCTAssertFalse(text(error).contains(code))
        }
        XCTAssertTrue(network.dialledHosts().isEmpty, "nothing was sent")
        XCTAssertTrue(app.store.load().servers.isEmpty)
    }

    // MARK: Cancelled key adds and replacements (finding 2)

    private let thirdKey = "vhk_third003_thirdKeyOfAnEntryForTestsOnly9876543"

    func testACancelledKeyAddSavesNoKeyAndNoServer() throws {
        let app = try start()
        let before = app.listBytes
        let early = refusal { try commands(app).add(host: typedHost, port: nil, key: otherKey, name: "", isCancelled: { true }) }
        XCTAssertEqual(early?.details?["outcome"], "cancelled")
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertEqual(app.listBytes, before)

        // The caller goes away while the Keychain call is out: the key it wrote goes again.
        let hook = HookedKeyStore(app.keys)
        app.hook = hook
        var gone = false
        hook.onSave = { gone = true }
        let late = refusal { try commands(app).add(host: typedHost, port: nil, key: otherKey, name: "", isCancelled: { gone }) }
        XCTAssertEqual(late?.details?["outcome"], "cancelled")
        XCTAssertTrue(app.keys.keys.isEmpty, "the key this add wrote is removed again")
        XCTAssertEqual(app.listBytes, before)
        XCTAssertTrue(network.dialledHosts().isEmpty)
        assertNoSecrets([text(early), text(late)])

        // A caller that stays gets the add.
        app.hook = nil
        let result = try offMain { try commands(app).add(host: typedHost, port: nil, key: otherKey, name: "Old box", isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "added")
        XCTAssertEqual(app.keys.keys.count, 1)
        XCTAssertEqual(app.store.load().servers.count, 1)
    }

    func testACancelledKeyReplacementLeavesTheOldKeyAsItWas() throws {
        let app = try start([bound("a-1", name: "Studio")], keys: ["a-1": savedKey])
        let before = app.store.load()
        let early = refusal { try commands(app).pairAgain("a-1", key: otherKey, isCancelled: { true }) }
        XCTAssertEqual(early?.details?["outcome"], "cancelled")
        XCTAssertEqual(app.keys.keys, ["a-1": savedKey])

        // Cancelled while the new item's Keychain call is out: the operation
        // never reaches the switch; its new item goes again.
        let hook = HookedKeyStore(app.keys)
        app.hook = hook
        var gone = false
        hook.onSave = { gone = true }
        let late = refusal { try commands(app).pairAgain("a-1", key: otherKey, isCancelled: { gone }) }
        XCTAssertEqual(late?.details?["outcome"], "cancelled")
        XCTAssertEqual(app.keys.keys, ["a-1": savedKey], "the old key was never touched; the new item is gone")
        XCTAssertEqual(app.store.load(), before)
        assertNoSecrets([text(early), text(late)])

        app.hook = nil
        let result = try offMain { try commands(app).pairAgain("a-1", key: otherKey, isCancelled: { false }) }
        XCTAssertEqual(result["outcome"], "paired_again")
        XCTAssertEqual(app.keys.savedKey(of: "a-1", in: app.store), otherKey)
        XCTAssertEqual(app.keys.items(of: "a-1").count, 1, "write-new, switch, delete-old: only the new item is left")
    }

    // MARK: A replacement works on the list as saved at its turn (finding 3)

    func testAKeyReplacementNeverBringsBackAServerRemovedBeforeItsTurn() throws {
        let app = try start([bound("a-1", name: "Studio"), SpeechServer(id: "b-2", host: typedHost)],
                            keys: ["a-1": savedKey, "b-2": otherKey])
        let hook = HookedKeyStore(app.keys)
        app.hook = hook
        // `servers remove` finishes after the command read the entry and before its turn.
        let owner = SpeechServerWriter.owner(of: app.store)
        let keys = app.keys
        hook.onLoad = { _ = owner.perform(keys: keys) { SpeechServerEdits().remove("a-1", in: $0) } }
        let error = refusal { try commands(app).pairAgain("a-1", key: thirdKey) }
        XCTAssertEqual(error?.details?["outcome"], "gone")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2"], "a removed server stays removed")
        XCTAssertEqual(app.keys.keys, ["b-2": otherKey], "and leaves no key behind")
        assertNoSecrets([text(error)])
    }

    func testAKeyReplacementKeepsARenameAndAMoveMadeBeforeItsTurn() throws {
        let app = try start([bound("a-1", name: "Studio"), SpeechServer(id: "b-2", host: typedHost)],
                            keys: ["a-1": savedKey, "b-2": otherKey])
        let hook = HookedKeyStore(app.keys)
        app.hook = hook
        let owner = SpeechServerWriter.owner(of: app.store)
        let keys = app.keys
        hook.onLoad = {
            owner.perform(keys: keys) { tx in
                _ = SpeechServerEdits().rename("a-1", to: "Kitchen", in: tx)
                _ = SpeechServerEdits().move("a-1", by: 1, in: tx)
            }
        }
        let result = try offMain { try commands(app).pairAgain("a-1", key: thirdKey) }
        XCTAssertEqual(result["outcome"], "paired_again")
        XCTAssertEqual(result["server"]?["name"], "Kitchen")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2", "a-1"])
        XCTAssertEqual(app.store.load().server(id: "a-1")?.name, "Kitchen")
        XCTAssertEqual(app.keys.savedKey(of: "a-1", in: app.store), thirdKey)
        XCTAssertEqual(app.keys.items(of: "a-1").count, 1)
        XCTAssertEqual(app.keys.keys["b-2"], otherKey)
    }

    func testTheFormSaveOfAnEditNeverBringsBackAServerRemovedBeforeItsTurn() throws {
        // The pane's Edit (the same `save` the command uses for a new key).
        let app = try start([bound("a-1", name: "Studio")], keys: ["a-1": savedKey])
        let entry = try XCTUnwrap(app.store.load().server(id: "a-1"))
        let owner = SpeechServerWriter.owner(of: app.store)
        _ = offMain { owner.perform(keys: app.keys) { SpeechServerEdits().remove("a-1", in: $0) } }
        let result = offMain { owner.perform(keys: app.keys) {
            SpeechServerEdits().save(ServerForm(name: "Kitchen", host: typedHost, port: "8788", key: thirdKey),
                                     editing: entry, hasSavedKey: true, in: $0)
        } }
        XCTAssertEqual(result, .gone)
        XCTAssertTrue(app.store.load().servers.isEmpty)
        XCTAssertTrue(app.keys.keys.isEmpty)
    }

    // MARK: A write the list refuses is never reported as done (finding 4)

    func testAMoveTheListRefusesSaysSoAndKeepsTheOrder() throws {
        let app = try start([bound("a-1"), SpeechServer(id: "b-2", host: typedHost)])
        let before = app.store.load()
        app.defaults.refuseList = true
        let error = refusal { try commands(app).move("b-2", up: true) }
        let owner = SpeechServerWriter.owner(of: app.store)
        let edits = offMain { owner.perform(keys: app.keys) { SpeechServerEdits().move("b-2", by: -1, in: $0) } }
        app.defaults.refuseList = false
        XCTAssertEqual(error?.code, .failed)

        XCTAssertFalse(edits.saved)
        XCTAssertEqual(edits.settings, before, "the list it reports is the list that is saved")
        XCTAssertEqual(app.store.load(), before)

        XCTAssertEqual(try offMain { try commands(app).move("b-2", up: true) }["moved"], true, "and a list that takes it moves")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["b-2", "a-1"])
    }

    func testAKeyAddTheListRefusesLeavesNoKeyBehind() throws {
        let app = try start()
        let before = app.store.load()
        app.defaults.refuseList = true
        let error = refusal { try commands(app).add(host: typedHost, port: nil, key: otherKey, name: "", isCancelled: { false }) }
        app.defaults.refuseList = false
        XCTAssertEqual(error?.details?["outcome"], "not_saved")
        XCTAssertTrue(app.keys.keys.isEmpty, "no orphan key")
        XCTAssertEqual(app.store.load(), before)
        assertNoSecrets([text(error)])
    }

    func testAKeyReplacementTheListRefusesKeepsTheOldKeyAndChoice() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        try app.store.save(SpeechServerSettings(location: .thisMac, servers: [bound("a-1")]))
        let before = app.store.load()
        app.defaults.refuseList = true
        let error = refusal { try commands(app).pairAgain("a-1", key: otherKey) }
        app.defaults.refuseList = false
        XCTAssertEqual(error?.details?["outcome"], "not_saved")
        XCTAssertEqual(app.keys.keys, ["a-1": savedKey], "the key that was there is still there")
        XCTAssertEqual(app.store.load(), before)
        XCTAssertEqual(app.store.load().location, .thisMac, "speech still runs where it ran")
        assertNoSecrets([text(error)])
    }

    func testARemoveTheListRefusesIsNotReportedAsDone() throws {
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        app.defaults.refuseList = true
        let error = refusal { try commands(app).remove("a-1") }
        app.defaults.refuseList = false
        XCTAssertEqual(error?.code, .failed)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a-1"], "still listed, and said to be")
        XCTAssertTrue(error?.hint?.contains("servers remove a-1") ?? false)
    }

    // MARK: found, check

    func testFoundListsTheServersOnThisNetworkAndWhichAreAdded() throws {
        let fake = FakeServerBrowser()
        fake.servers = [FoundServer(serverID: serverX, name: "speech-box", platform: "linux", pairing: true, host: tailnet, port: 8788),
                        FoundServer(serverID: serverY, name: "Studio", platform: "macos", pairing: false, host: "100.64.0.6", port: 8788)]
        browser = fake
        let app = try start([bound("a-1", serverID: serverY)])
        let result = try commands(app).found(seconds: 1)
        XCTAssertEqual(result["state"], "ready")
        XCTAssertEqual(result["servers"], [
            ["server_id": .string(serverX), "name": "speech-box", "platform": "linux", "pairing": true, "host": .string(tailnet),
             "port": 8788, "added": nil],
            ["server_id": .string(serverY), "name": "Studio", "platform": "macos", "pairing": false, "host": "100.64.0.6",
             "port": 8788, "added": "a-1"],
        ])
        XCTAssertEqual(fake.stops, 1, "it stops looking")
        XCTAssertEqual(refusal { try commands(app).found(seconds: 0) }?.code, .invalidArgument)

        fake.state = .denied
        XCTAssertEqual(refusal { try commands(app).found(seconds: 5) }?.code, .needsHuman, "Local Network access is a person's choice")
        browser = nil
        XCTAssertEqual(refusal { try commands(app).found(seconds: 1) }?.code, .unavailable)
    }

    func testCheckShowsTheLightAndSavesTheServersOwnName() throws {
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: savedKey)
        hub.reportedAddresses = [(tailnet, "tailscale")]
        network.place(hub, at: tailnet)
        let app = try start([bound("a-1")], keys: ["a-1": savedKey])
        let result = try offMain { try commands(app).check("a-1") }
        XCTAssertEqual(result["light"]?["state"], "ready")
        XCTAssertEqual(result["light"]?["title"], "Ready")
        XCTAssertEqual(result["server"]?["reported_name"], "speech-box")
        XCTAssertEqual(app.store.load().server(id: "a-1")?.reportedName, "speech-box")
        hub.up = false
        let offline = try offMain { try commands(app).check("a-1") }
        XCTAssertEqual(offline["light"]?["state"], "offline")
        XCTAssertNotNil(offline["light"]?["cause"]?.stringValue)
        assertNoSecrets([result.encodedString(), offline.encodedString()])
    }

    func testEveryLightHasAState() {
        let lights: [(ServerLight, String)] = [
            (.notSetUp, "not_set_up"), (.notChecked, "not_checked"), (.checking, "checking"),
            (.ready(ServerEngines(whisper: true, kokoro: false, piper: false)), "ready"),
            (.offline(.networkClosed(network: "lan")), "offline"), (.badKey(.revoked), "bad_key"),
        ]
        for (light, state) in lights {
            let json = SpeechServerCommands.lightJSON(light)
            XCTAssertEqual(json["state"], .string(state))
            XCTAssertEqual(json["title"], .string(light.titleKey))
        }
        XCTAssertEqual(SpeechServerCommands.lightJSON(.offline(.networkClosed(network: "lan")))["network"], "lan")
        XCTAssertEqual(SpeechServerCommands.lightJSON(.badKey(.missingScope))["problem"], "missing_scope")
    }
}

// MARK: - The control commands

/// `servers.*` on the control channel: consent before anything is read or
/// sent, the Mac-only answer, and a caller that goes away mid-pairing.
final class ServersControlCommandTests: XCTestCase {
    private let code = "K7QM2XFD"
    private let host = "100.64.0.5"
    private var network: PathTestNetwork!
    private var bench: PairBench!
    private var savedMake: (() -> SpeechServerCommands?)!

    override func setUpWithError() throws {
        network = try PathTestNetwork()
        savedMake = ServersControlCommands.make
        try start(storage: .memory)
    }

    /// The bench and the commands over it. Preferences only in memory by
    /// default (`TestDefaults`, #21): these tests are about the commands, not
    /// about persistence, so a write the preferences daemon drops, or a flush
    /// it fails, on a loaded machine can't change their result. A test that
    /// relaunches over the saved values starts again with `.platform`.
    private func start(storage: TestDefaults.Storage) throws {
        bench?.close()
        bench = try PairBench(network: network, servers: [SpeechServer(id: "old-1", host: "198.51.100.20")],
                              keys: ["old-1": "vhk_saved001_savedKeyOfAnEntryForTestsOnly012345"], storage: storage)
        let network = network!, bench = bench!
        ServersControlCommands.make = {
            SpeechServerCommands(store: bench.store, keyStore: bench.keyStore, dial: { network.dial($0, $1, $2) },
                                 environment: { network.currentEnvironment }, thisMacName: "my-macbook", makeID: { "paired-1" })
        }
    }

    override func tearDown() {
        ServersControlCommands.make = savedMake
        bench?.close()
        network?.stop()
    }

    private func hub() throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b", acceptedKey: nil)
        hub.pairingCode = code
        hub.reportedAddresses = [(host, "tailscale")]
        network.place(hub, at: host)
        return hub
    }

    private func send(_ cmd: String, _ args: JSONValue, replier: ((ControlReplyRecorder) -> ControlReplier)? = nil,
                      file: StaticString = #filePath, line: UInt = #line) -> ControlResult? {
        let recorder = ControlReplyRecorder()
        let reply = replier?(recorder) ?? recorder.replier()
        let handler = ServersControlCommands.handlers[cmd]
        XCTAssertNotNil(handler, cmd, file: file, line: line)
        handler?(ControlCall(request: ControlRequest(cmd: cmd, args: args), body: Data(), reply: reply, appState: nil))
        XCTAssertTrue(recorder.wait(timeout: 15), "\(cmd) never replied", file: file, line: line)
        return recorder.result
    }

    /// Remove when the Keychain refuses to delete the key: the server is
    /// removed and the reply says the key is not deleted yet
    /// (`key_deleted: false`), never a bare success. The key's item is
    /// recorded, and the next run's first change deletes it.
    func testARemoveWhoseKeyTheKeychainKeepsSaysSoAndTheNextRunDeletesIt() throws {
        try start(storage: .platform) // the next run reads what was saved
        bench.keys.deleteFailure = .keychain(status: -25244)
        let removed = send("servers.remove", ["server": "old-1", "confirm": true])
        bench.keys.deleteFailure = nil
        XCTAssertEqual(removed?.ok, true, "\(String(describing: removed?.error))")
        XCTAssertEqual(removed?.result?["removed"]?["id"], "old-1")
        XCTAssertEqual(removed?.result?["key_deleted"], false, "the reply says the key is still there")
        XCTAssertEqual(bench.store.load().servers, [], "the server is removed")
        XCTAssertNotNil(bench.keys.keys["old-1"], "the Keychain kept the key")
        let recorded = try XCTUnwrap(bench.defaults.data(forKey: SpeechServerWriter.itemsToCheckKey))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: recorded), ["old-1"], "recorded for the next change")

        // The next run: a new preferences object over the same saved values
        // (so a new owner), and its first change.
        let relaunched = ThrowawayDefaults.open(bench.suite) { RefusingDefaults(suite: $0) }
        let store = SpeechServerSettingsStore(defaults: relaunched, notifications: NotificationCenter())
        let owner = SpeechServerWriter.owner(of: store)
        XCTAssertFalse(owner === SpeechServerWriter.owner(of: bench.store))
        let keys = bench.keys
        _ = offMain { owner.perform(keys: keys) { SpeechServerEdits().setLocation(.thisMac, in: $0) } }
        XCTAssertNil(bench.keys.keys["old-1"], "the next run deletes it")
        XCTAssertNil(relaunched.object(forKey: SpeechServerWriter.itemsToCheckKey), "nothing is left to check")
    }

    func testEveryServersCommandHasAHandler() {
        XCTAssertEqual(Set(ServersControlCommands.handlers.keys), Set(ControlServers.commands))
    }

    func testAddingPairingAgainAndRemovingNeedConsentBeforeAnythingIsSent() throws {
        try assertConsentComesBeforeAnythingIsSent()
    }

    /// #21: under load in CI the last remove sometimes replied with no
    /// removed server, as when the preferences daemon doesn't keep the list
    /// it just wrote (its read-back fails and nothing is removed). The test's
    /// preferences live only in memory, so a daemon that loses that list
    /// can't change the result.
    func testConsentThenAddAndRemoveWhateverThePreferencesDaemonKeeps() throws {
        try assertConsentComesBeforeAnythingIsSent(daemonLosesTheRemoval: true)
    }

    /// `daemonLosesTheRemoval`: right after the remove writes the list, the
    /// platform's preferences for this suite (another object over the same
    /// name, not the bench's) lose it again, before the write is read back
    /// and checked.
    private func assertConsentComesBeforeAnythingIsSent(daemonLosesTheRemoval: Bool = false) throws {
        let platform = ThrowawayDefaults.open(bench.suite)
        let drop = DropOnce()
        bench.defaults.onListRead = { [weak defaults = bench.defaults] in
            guard let defaults, drop.fires(listWrites: defaults.listWrites) else { return }
            platform.removeObject(forKey: SpeechServerSettingsStore.serversKey)
        }
        let hub = try hub()
        let before = bench.listBytes
        let gated: [(String, JSONValue)] = [
            ("servers.add", ["host": .string(host), "code": .string(code)]),
            ("servers.add", ["link": "voicehub://pair?code=K7QM2XFD"]),
            ("servers.add", ["host": .string(host), "key": "vhk_other080_secondServersSecret987654321"]),
            ("servers.pair_again", ["server": "1", "code": .string(code)]),
            ("servers.remove", ["server": "1"]),
            ("servers.remove", ["server": "1", "confirm": false]),
        ]
        for (cmd, args) in gated {
            let result = send(cmd, args)
            XCTAssertEqual(result?.error?.code, .confirmationRequired, cmd)
            XCTAssertTrue(result?.error?.message.hasPrefix(ControlConsent.checkFirst) ?? false, cmd)
            XCTAssertFalse(result?.error?.message.contains(code) ?? true)
        }
        for (cmd, args) in [("servers.remove_key", ["server": "1"] as JSONValue), ("servers.reset", [:])] {
            XCTAssertEqual(send(cmd, args)?.error?.code, .confirmationRequired, cmd)
        }
        XCTAssertTrue(hub.log.isEmpty, "nothing was sent to the server")
        XCTAssertTrue(network.dialledHosts().isEmpty)
        XCTAssertEqual(bench.listBytes, before)
        XCTAssertEqual(bench.keys.keys.count, 1)

        let added = send("servers.add", ["host": .string(host), "code": .string(code), "confirm": true])
        XCTAssertEqual(added?.ok, true, "\(String(describing: added?.error))")
        XCTAssertEqual(added?.result?["outcome"], "added")
        XCTAssertEqual(bench.keys.keys["paired-1"], hub.pairedKey)
        XCTAssertFalse(added?.result?.encodedString().contains(hub.pairedKey) ?? true)
        if daemonLosesTheRemoval { drop.arm(afterListWrites: bench.defaults.listWrites) }
        let removed = send("servers.remove", ["server": "old-1", "confirm": true])
        XCTAssertEqual(removed?.result?["removed"]?["id"], "old-1")
        XCTAssertEqual(bench.store.load().servers.map(\.id), ["paired-1"])
        XCTAssertEqual(drop.fired, daemonLosesTheRemoval, "the remove's write was read back")
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.serversKey),
                     "nothing of this test goes through the preferences daemon")
    }

    func testOneCredentialAtATime() throws {
        let error = send("servers.add", ["host": .string(host), "code": .string(code), "key": "vhk_x", "confirm": true])?.error
        XCTAssertEqual(error?.code, .invalidArgument)
        XCTAssertEqual(send("servers.add", ["link": "voicehub://pair", "host": .string(host), "confirm": true])?.error?.code,
                       .invalidArgument, "a link says where the server is")
        XCTAssertEqual(send("servers.pair_again", ["server": "1", "confirm": true])?.error?.code, .invalidArgument)
        XCTAssertEqual(send("servers.move", ["server": "1", "direction": "sideways"])?.error?.code, .invalidArgument)
        XCTAssertTrue(network.dialledHosts().isEmpty)
    }

    func testACallerThatIsGoneCancelsThePairing() throws {
        let hub = try hub()
        let before = bench.listBytes
        // The command went away (Ctrl-C): every write to it fails. Closing the
        // connection tells the recorder the handler is done.
        let result = send("servers.add", ["host": .string(host), "code": .string(code), "confirm": true]) { recorder in
            let real = recorder.replier()
            return ControlReplier(requestID: "gone", write: { _ in false }, close: { real.fail(.failed, "closed") })
        }
        XCTAssertEqual(result?.error?.message, "closed")
        XCTAssertFalse(hub.log.contains("POST /pair"), "the code is not sent to a command that is gone")
        XCTAssertEqual(bench.listBytes, before)
        XCTAssertEqual(bench.keys.keys.count, 1)
    }

    /// A command that went away (Ctrl-C, a closed socket) saves no key and no
    /// entry, and replaces no key: the key paths ask as the code path does.
    func testACallerThatIsGoneSavesNoKeyAndReplacesNoKey() throws {
        let before = bench.listBytes
        let savedKeys = bench.keys.keys
        let newKey = "vhk_other080_secondServersSecret987654321"
        let gone: (ControlReplyRecorder) -> ControlReplier = { recorder in
            let real = recorder.replier()
            return ControlReplier(requestID: "gone", write: { _ in false }, close: { real.fail(.failed, "closed") })
        }
        let add = send("servers.add", ["host": .string(host), "key": .string(newKey), "confirm": true], replier: gone)
        XCTAssertEqual(add?.error?.message, "closed")
        let again = send("servers.pair_again", ["server": "old-1", "key": .string(newKey), "confirm": true], replier: gone)
        XCTAssertEqual(again?.error?.message, "closed")
        XCTAssertEqual(bench.listBytes, before, "no entry")
        XCTAssertEqual(bench.keys.keys, savedKeys, "no key saved, none replaced")

        // The same commands from a caller that stays.
        let added = send("servers.add", ["host": .string(host), "key": .string(newKey), "confirm": true])
        XCTAssertEqual(added?.ok, true, "\(String(describing: added?.error))")
        XCTAssertEqual(added?.result?["outcome"], "added")
        let replaced = send("servers.pair_again", ["server": "old-1", "key": .string(newKey), "confirm": true])
        XCTAssertEqual(replaced?.result?["outcome"], "paired_again")
        XCTAssertEqual(bench.keys.savedKey(of: "old-1", in: bench.store), newKey)
        XCTAssertEqual(bench.keys.items(of: "old-1").count, 1, "the old item is deleted after the switch")
        XCTAssertFalse((added?.result?.encodedString() ?? "").contains(newKey))
    }

    /// `server_id` (from `servers.found`) reaches the pairing target: the
    /// code goes only to that server, and an id that can't be read is refused
    /// instead of meaning "any server".
    func testAFoundServersIdIsPassedOnAndNeverMeansAnyServer() throws {
        let hub = try hub()
        let before = bench.listBytes
        let args = { (id: String) -> JSONValue in
            ["host": .string(self.host), "code": .string(self.code), "server_id": .string(id), "confirm": true]
        }
        let other = send("servers.add", args("0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d"))?.error
        XCTAssertEqual(other?.details?["outcome"], "refused")
        XCTAssertEqual(other?.details?["reason"], "other_device")
        XCTAssertFalse(hub.log.contains("POST /pair"), "a server that isn't the one found never gets the code")
        XCTAssertEqual(send("servers.add", args("nope"))?.error?.code, .invalidArgument)
        XCTAssertEqual(send("servers.add", ["link": "voicehub://pair", "server_id": "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b", "confirm": true])?.error?.code,
                       .invalidArgument, "a link names its own server")
        XCTAssertEqual(send("servers.add", ["host": .string(host), "key": "vhk_x", "server_id": "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b", "confirm": true])?.error?.code,
                       .invalidArgument, "a key is sent to no server")
        XCTAssertFalse(hub.log.contains("POST /pair"))
        XCTAssertEqual(bench.listBytes, before)

        let found = send("servers.add", args("6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"))
        XCTAssertEqual(found?.result?["outcome"], "added", "\(String(describing: found?.error))")
        XCTAssertTrue(hub.log.contains("POST /pair"))
    }

    func testWithoutAListEveryCommandSaysItIsMacOnly() {
        ServersControlCommands.make = { nil }
        for cmd in ["servers.list", "servers.check"] {
            let error = send(cmd, ["server": "1"])?.error
            XCTAssertEqual(error?.code, .unavailable, cmd)
            XCTAssertEqual(error?.message, ControlServers.macOnly.message)
        }
    }
}

/// Found on this network, scripted.
final class FakeServerBrowser: ServerBrowsing {
    var servers: [FoundServer] = []
    var state = ServerBrowseState.ready
    private(set) var stops = 0

    func start(_ changed: @escaping ([FoundServer], ServerBrowseState) -> Void) {
        let servers = servers, state = state
        DispatchQueue.global().async { changed(servers, state) }
    }

    func stop() { stops += 1 }
}

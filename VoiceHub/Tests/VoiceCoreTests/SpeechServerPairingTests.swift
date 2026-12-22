import Foundation
import XCTest
@testable import VoiceCore

/// Adding a server, or pairing one again, with a one-time code (#96, design
/// §3; PR 4's pairing tests): real clients against fake servers. The code
/// goes only to the server the link or entry names; the key that comes back
/// reaches only the Keychain; nothing is saved until the binding steps pass.
final class SpeechServerPairingTests: XCTestCase {
    private let serverX = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private let serverY = "0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d"
    private let lan = "192" + ".168.1.10"
    private let tailnet = "100.64.0.5"
    private let code = "K7QM2XFD"

    private var network: PathTestNetwork!
    /// Every bench the test started, so one replaced by the next is still
    /// checked and closed (#34); `PairBench.close` checks each.
    private var benches: [PairBench] = []

    override func setUpWithError() throws {
        network = try PathTestNetwork()
    }

    override func tearDown() {
        benches.forEach { $0.close() }
        benches = []
        network?.stop()
    }

    /// Server X at both addresses, waiting for `code`, reporting both.
    @discardableResult
    private func serverWaiting(at hosts: [String]? = nil, id: String? = nil) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: id ?? serverX, acceptedKey: nil)
        hub.pairingCode = code
        hub.reportedAddresses = [(lan, "lan"), (tailnet, "tailscale")]
        for host in hosts ?? [lan, tailnet] { network.place(hub, at: host) }
        return hub
    }

    private func start(_ servers: [SpeechServer] = [], keys: [String: String] = [:]) throws -> PairBench {
        let bench = try PairBench(network: network, servers: servers, keys: keys)
        benches.append(bench)
        return bench
    }

    private func link(_ addresses: [String]? = nil, id: String? = nil) -> SpeechServerConnect.PairTarget {
        .init(addresses: addresses ?? [tailnet, lan], port: SpeechServer.defaultPort, serverID: id ?? serverX, typed: false)
    }

    // MARK: Adding

    func testALinkAddsABoundServerWithItsOwnKeyAndEveryAddress() throws {
        let hub = try serverWaiting()
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: "k7qm-2xfd"), .added(id: "paired-1"))
        let saved = try XCTUnwrap(app.saved)
        XCTAssertEqual(saved.serverID, serverX)
        XCTAssertEqual(saved.keyName, "my-macbook")
        XCTAssertEqual(saved.addresses.map(\.host), [lan, tailnet], "every address the server reports")
        XCTAssertTrue(saved.addresses.allSatisfy { $0.source == .server }, "nothing typed: the link only pointed the way")
        XCTAssertEqual(app.keys.keys, ["paired-1": hub.pairedKey], "the key went to the Keychain")
        XCTAssertEqual(hub.log, ["GET /health", "POST /pair", "GET /voices", "POST /stt", "GET /server/info"])
        XCTAssertEqual(hub.keyed, ["GET /voices", "POST /stt", "GET /server/info"], "the code is sent with no key")
        XCTAssertFalse(network.dialledHosts().contains(tailnet), "Local network first: Tailscale was never needed")
        let bytes = try XCTUnwrap(app.listBytes)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("vhk_"), "no key in preferences")
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(code))
    }

    func testATypedAddressStaysTyped() throws {
        try serverWaiting()
        let app = try start()
        let target = SpeechServerConnect.PairTarget(addresses: [tailnet], port: SpeechServer.defaultPort, serverID: nil, typed: true)
        XCTAssertEqual(app.connect.pair(target, code: code, name: "Studio"), .added(id: "paired-1"))
        let saved = try XCTUnwrap(app.saved)
        XCTAssertEqual(saved.name, "Studio")
        XCTAssertEqual(saved.addresses.first, ServerAddressRecord(host: tailnet, network: .tailscale, source: .typed))
        XCTAssertEqual(Set(saved.addresses.filter { $0.source == .server }.map(\.host)), [lan, tailnet])
    }

    func testTheCodeGoesOnlyToTheServerTheLinkNames() throws {
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        other.pairingCode = code
        network.place(other, at: lan)
        let right = try serverWaiting(at: [tailnet])
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: code), .added(id: "paired-1"))
        XCTAssertEqual(other.log, ["GET /health"], "another device answers on the LAN: no code for it")
        XCTAssertEqual(right.log.first, "GET /health")
        XCTAssertTrue(right.log.contains("POST /pair"))

        let alone = try PathTestNetwork()
        alone.place(other, at: lan)
        let lonely = try PairBench(network: alone, servers: [])
        defer { lonely.close() }
        XCTAssertEqual(lonely.connect.pair(link([lan]), code: code), .refused(.otherDevice))
        XCTAssertEqual(other.log, ["GET /health", "GET /health"])
        XCTAssertNil(lonely.saved)
    }

    // MARK: What the person is told

    func testAWrongCodeSaysHowManyTriesAreLeftAndSavesNothing() throws {
        let hub = try serverWaiting()
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: "0000-0000"), .wrongCode(triesLeft: 4))
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertEqual(hub.log, ["GET /health", "POST /pair"])
        XCTAssertEqual(app.connect.pair(link(), code: code), .added(id: "paired-1"), "the window stays open")
    }

    func testNoCodeWaitingIsSaidBeforeAnyCodeIsSent() throws {
        let hub = try serverWaiting()
        hub.pairingCode = nil
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: code), .notWaiting)
        XCTAssertFalse(hub.log.contains("POST /pair"))
    }

    func testACodeThatEndsBetweenHealthAndPairIsClosed() throws {
        let hub = try serverWaiting()
        hub.pairingCode = nil
        hub.healthSaysPairing = true
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: code), .codeClosed)
        XCTAssertNil(app.saved)
    }

    func testAnOlderServerOffersTheKeyField() throws {
        let old = try FakeVoiceHub(id: nil, acceptedKey: nil)
        network.place(old, at: lan)
        let app = try start()
        let typed = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: true)
        XCTAssertEqual(app.connect.pair(typed, code: code), .olderServer)
        XCTAssertEqual(old.log, ["GET /health"])

        let noPairing = try serverWaiting(at: [tailnet], id: serverY)
        noPairing.pairBehaviour = .notFound
        XCTAssertEqual(app.connect.pair(link([tailnet], id: serverY), code: code), .olderServer,
                       "an id but no pairing field: a server from before #96")
        XCTAssertFalse(noPairing.log.contains("POST /pair"))
    }

    func testALostAnswerAddsNothingAndSaysToPairAgain() throws {
        for behaviour in [FakeVoiceHub.PairBehaviour.dropAfterUse, .failAfterUse] {
            let hub = try serverWaiting()
            hub.pairBehaviour = behaviour
            let app = try start()
            XCTAssertEqual(app.connect.pair(link(), code: code), .unfinished, "\(behaviour)")
            XCTAssertNil(app.saved)
            XCTAssertTrue(app.keys.keys.isEmpty)
            app.close()
        }
    }

    func testAKeyFromAnotherServerIDIsNotKept() throws {
        let hub = try serverWaiting()
        hub.pairedServerID = serverY
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: code), .unfinished)
        XCTAssertFalse(hub.log.contains("GET /voices"), "the key is not even tried")
        XCTAssertNil(app.saved)
    }

    func testNothingAnswersOrTheSwitchIsOff() throws {
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: code), .refused(.unreachable))
        let hub = try serverWaiting(at: [lan])
        hub.closedNetwork = "lan"
        XCTAssertEqual(app.connect.pair(link([lan]), code: code), .refused(.networkClosed(network: .lan, why: "switch_off")))
        XCTAssertFalse(hub.log.contains("POST /pair"))
    }

    func testACodeOfTheWrongShapeSendsNothing() throws {
        try serverWaiting()
        let app = try start()
        XCTAssertEqual(app.connect.pair(link(), code: "K7QM-2XF"), .invalid)
        XCTAssertEqual(app.connect.pair(link(["8.8.8.8x"]), code: code), .invalid)
        XCTAssertTrue(network.dialledHosts().isEmpty)
    }

    // MARK: Already in the list, Pair again

    func testAServerAlreadyInTheListIsAskedAboutFirst() throws {
        let hub = try serverWaiting()
        let entry = SpeechServer(id: "known", name: "Box", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([entry], keys: ["known": "vhk_old0001_oldSecretThatTheServerRevokes0123456"])
        XCTAssertEqual(app.connect.pair(link(), code: code), .alreadyAdded(entryID: "known"))
        XCTAssertFalse(hub.log.contains("POST /pair"), "nothing sent before the person says Pair again")

        XCTAssertEqual(app.connect.pair(link(), code: code, replacing: "known"), .pairedAgain(id: "known"))
        XCTAssertEqual(app.keys.savedKey(of: "known", in: app.store), hub.pairedKey, "the new key in a new item of the same entry")
        XCTAssertEqual(app.keys.keys.count, 1, "the old item is deleted after the switch")
        XCTAssertEqual(app.store.load().servers.map(\.id), ["known"], "no second entry")
        XCTAssertEqual(app.saved?.name, "Box")
    }

    func testPairAgainOnAnEntryOfAnotherServerSendsNoCode() throws {
        let hub = try serverWaiting(at: [lan], id: serverY)
        let entry = SpeechServer(id: "known", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .typed)],
                                 serverID: serverX)
        let app = try start([entry])
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: false)
        XCTAssertEqual(app.connect.pair(target, code: code, replacing: "known"), .refused(.otherDevice))
        XCTAssertEqual(hub.log, ["GET /health"])
    }

    func testPairAgainBindsAnOlderServersEntryOnceItIsUpdated() throws {
        let hub = try serverWaiting()
        let legacy = SpeechServer(id: "legacy", name: "", host: lan)
        let app = try start([legacy], keys: ["legacy": "vhk_old0001_oldSecretThatTheServerRevokes0123456"])
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: false)
        XCTAssertEqual(app.connect.pair(target, code: code, replacing: "legacy"), .pairedAgain(id: "legacy"))
        XCTAssertEqual(app.saved?.serverID, serverX)
        XCTAssertEqual(app.saved?.addresses.first, ServerAddressRecord(host: lan, network: .lan, source: .typed))
        XCTAssertEqual(app.keys.savedKey(of: "legacy", in: app.store), hub.pairedKey)
    }

    // MARK: Saving (B7)

    func testAKeychainRefusalKeepsTheKeyInMemoryForOneMoreTry() throws {
        let hub = try serverWaiting()
        let app = try start()
        app.keys.failure = .keychain(status: -25293)
        let outcome = app.connect.pair(link(), code: code)
        guard case .notSaved(let pending) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertNil(app.saved)
        XCTAssertEqual(pending.keyName, "my-macbook")
        for text in [String(describing: outcome), String(reflecting: outcome), String(describing: pending)] {
            XCTAssertFalse(text.contains("vhk_"), text)
        }
        var dumped = ""
        dump(outcome, to: &dumped)
        XCTAssertFalse(dumped.contains("vhk_"), dumped)

        let sent = hub.log.count
        app.keys.failure = nil
        XCTAssertEqual(app.connect.save(pending), .added(id: "paired-1"))
        XCTAssertEqual(hub.log.count, sent, "saving again asks the server nothing")
        XCTAssertEqual(app.keys.keys, ["paired-1": hub.pairedKey])
        XCTAssertEqual(app.saved?.serverID, serverX)
    }

    func testARefusedListWriteLeavesNoKeyBehind() throws {
        try serverWaiting()
        let app = try start()
        app.defaults.refuseList = true
        guard case .notSaved = app.connect.pair(link(), code: code) else { return XCTFail("saved") }
        XCTAssertTrue(app.keys.keys.isEmpty, "the key is removed again when the list can't be written")
        XCTAssertNil(app.saved)
    }

    // MARK: Settings (the model behind B4, B4l, B5, B7)

    private func model(_ app: PairBench) -> SpeechServersModel {
        let network = network!
        return SpeechServersModel(store: app.store, keyStore: app.keys, dial: { network.dial($0, $1, $2) },
                                  thisMacName: "my-macbook")
    }

    private func linkURL(_ addresses: [String]? = nil) -> URL {
        let server = VoiceAppState.ServerSelf(id: serverX, name: "speech-box", platform: "linux", version: nil)
        let text = PairingLink.make(code: "K7QM-2XFD", server: server, port: SpeechServer.defaultPort,
                                    addresses: (addresses ?? [lan, tailnet]).map { ($0, ClientNetworkKind.classify($0) ?? .lan) })
        return URL(string: text)!
    }

    /// Runs the main queue until the code exchange is over.
    private func finish(_ model: SpeechServersModel, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while model.isPairing, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(model.isPairing, "the exchange did not finish", file: file, line: line)
        let settle = Date().addingTimeInterval(0.2)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testOpeningALinkOnlyFillsTheFormUntilConnect() throws {
        let hub = try serverWaiting()
        let app = try start()
        let model = model(app)
        model.openLink(linkURL())
        XCTAssertTrue(model.isEditing)
        XCTAssertEqual(model.link?.name, "speech-box")
        XCTAssertEqual(model.pairServerName, "speech-box")
        XCTAssertTrue(network.dialledHosts().isEmpty, "nothing is sent before Connect")
        XCTAssertTrue(hub.requests.isEmpty)

        model.connect()
        finish(model)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.location, .servers)
        XCTAssertEqual(model.rows.map(\.id).count, 1)
        XCTAssertEqual(app.saved?.serverID, serverX)
        XCTAssertEqual(app.keys.keys.values.first, hub.pairedKey)
        XCTAssertNil(model.link, "the code is forgotten once used")
    }

    func testALinkThatCantBeUsedSaysSoAndSendsNothing() throws {
        let app = try start()
        let model = model(app)
        model.openLink(URL(string: "voicehub://pair?code=K7QM2XFD&id=\(serverX)&port=8788&a=8.8.8.8")!)
        XCTAssertTrue(model.isEditing)
        XCTAssertTrue(model.linkUnusable)
        model.connect()
        XCTAssertFalse(model.isPairing)
        XCTAssertTrue(network.dialledHosts().isEmpty)
    }

    func testTheWordsNameTheServerAndTheCommandToRun() throws {
        let hub = try serverWaiting()
        let app = try start()
        let model = model(app)
        model.startAdding()
        XCTAssertEqual(model.addMethod, .code, "a code is the default for a new server")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair my-macbook")
        model.hostText = lan
        model.codeText = "K7QM-2XF"
        model.connect()
        XCTAssertEqual(model.pairMessage, "Type the 8-character code that voice-hub --yes pair my-macbook shows.")
        XCTAssertTrue(network.dialledHosts().isEmpty)

        model.codeText = "0000-0000"
        model.connect()
        finish(model)
        XCTAssertEqual(model.pairMessage, "Wrong code. 4 tries left.")
        XCTAssertEqual(model.codeText, "", "a wrong code leaves the field")
        XCTAssertTrue(model.isEditing)

        hub.pairingCode = nil
        model.codeText = code
        model.connect()
        finish(model)
        XCTAssertEqual(model.pairMessage, "\(lan) isn't waiting for a device. On \(lan) run: voice-hub --yes pair my-macbook")
        XCTAssertNil(app.saved)
    }

    func testAServerAlreadyAddedIsPairedAgainOnlyOnceThePersonSaysSo() throws {
        let hub = try serverWaiting()
        let entry = SpeechServer(id: "known", name: "Box", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([entry], keys: ["known": "vhk_old0001_oldSecretThatTheServerRevokes0123456"])
        let model = model(app)
        model.openLink(linkURL())
        model.connect()
        finish(model)
        XCTAssertEqual(model.pairMessage, "Box is already added. Pair it again? Its key on this Mac is replaced.")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair my-macbook")
        XCTAssertFalse(hub.log.contains("POST /pair"))

        model.connect()
        finish(model)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(app.keys.savedKey(of: "known", in: app.store), hub.pairedKey)
        XCTAssertEqual(app.keys.keys.count, 1)
        XCTAssertEqual(model.rows.map(\.id), ["known"])
    }

    func testPairAgainFromARowReplacesThatRowsKey() throws {
        let hub = try serverWaiting()
        let entry = SpeechServer(id: "known", name: "Box", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([entry], keys: ["known": "vhk_old0001_oldSecretThatTheServerRevokes0123456"])
        let model = model(app)
        model.startPairingAgain("known")
        XCTAssertEqual(model.addMethod, .code)
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair my-macbook")
        XCTAssertEqual(model.pairServerName, "Box")
        model.codeText = code
        model.connect()
        finish(model)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(app.keys.savedKey(of: "known", in: app.store), hub.pairedKey)
        XCTAssertEqual(app.keys.keys.count, 1)
    }

    func testAKeychainRefusalOffersAnotherTryAndCancelNamesTheKeyLeftOnTheServer() throws {
        try serverWaiting()
        let app = try start()
        let model = model(app)
        app.keys.failure = .keychain(status: -25293)
        model.openLink(linkURL())
        model.connect()
        finish(model)
        XCTAssertTrue(model.hasPendingKey)
        XCTAssertEqual(model.pairMessage, "Couldn't save the key in this Mac's Keychain. Nothing was added. Connect tries again.")
        XCTAssertFalse(String(describing: model).contains("vhk_"))
        var dumped = ""
        dump(model, to: &dumped)
        XCTAssertFalse(dumped.contains("vhk_"), "the held key never reaches a dump")

        model.cancelEditing()
        XCTAssertFalse(model.hasPendingKey, "Cancel drops the key")
        XCTAssertEqual(model.notice, "speech-box made a key for my-macbook that this Mac didn't keep. Remove it there: voice-hub --yes keys revoke my-macbook")
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
    }

    func testUseAKeyInsteadStillAddsWithAPastedKey() throws {
        let app = try start()
        let model = model(app)
        model.startAdding()
        model.useKeyInstead()
        XCTAssertEqual(model.addMethod, .key)
        model.usePairingCode()
        XCTAssertEqual(model.addMethod, .code)
        model.openLink(linkURL())
        model.useKeyInstead()
        XCTAssertEqual(model.addMethod, .code, "a link always pairs with its code")
    }

    // MARK: Found on this network (B1–B3)

    private final class FakeBrowser: ServerBrowsing {
        var changed: (([FoundServer], ServerBrowseState) -> Void)?
        var stops = 0
        func start(_ changed: @escaping ([FoundServer], ServerBrowseState) -> Void) { self.changed = changed }
        func stop() { stops += 1; changed = nil }
    }

    private func drain() {
        let until = Date().addingTimeInterval(0.1)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testAServerFoundOnThisNetworkIsPairedWithItsCodeAndOnlyIt() throws {
        let hub = try serverWaiting()
        let app = try start()
        let browser = FakeBrowser()
        let network = network!
        let model = SpeechServersModel(store: app.store, keyStore: app.keys, dial: { network.dial($0, $1, $2) },
                                       thisMacName: "my-macbook", makeBrowser: { browser })
        XCTAssertNil(model.browseState, "nothing is looked for until Add")
        model.startAdding()
        XCTAssertEqual(model.browseState, .looking)
        var found = FoundServer(serverID: serverX, name: "speech-box", platform: "linux", pairing: true)
        browser.changed?([found], .ready)
        drain()
        XCTAssertEqual(model.found.map(\.id), [serverX])
        model.pick(serverX)
        XCTAssertEqual(model.hostText, "", "not resolved yet: nothing to pick")

        found.host = lan
        found.port = SpeechServer.defaultPort
        browser.changed?([found], .ready)
        drain()
        model.pick(serverX)
        XCTAssertEqual(model.hostText, lan)
        XCTAssertEqual(model.pairServerName, "speech-box")
        model.codeText = code
        model.connect()
        finish(model)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(app.saved?.serverID, serverX)
        XCTAssertTrue(app.saved?.addresses.allSatisfy { $0.source == .server } == true, "a found address is not a typed one")
        XCTAssertEqual(hub.log.first, "GET /health")
        XCTAssertNil(model.browseState, "looking stops with the form")
        XCTAssertGreaterThanOrEqual(browser.stops, 1)
    }

    func testAPickedServerThatAnswersAsAnotherGetsNoCode() throws {
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        other.pairingCode = code
        network.place(other, at: lan)
        let app = try start()
        let browser = FakeBrowser()
        let network = network!
        let model = SpeechServersModel(store: app.store, keyStore: app.keys, dial: { network.dial($0, $1, $2) },
                                       thisMacName: "my-macbook", makeBrowser: { browser })
        model.startAdding()
        browser.changed?([FoundServer(serverID: serverX, name: "speech-box", platform: "linux", pairing: true,
                                      host: lan, port: SpeechServer.defaultPort)], .ready)
        drain()
        model.pick(serverX)
        model.codeText = code
        model.connect()
        finish(model)
        XCTAssertEqual(other.log, ["GET /health"], "the record said X; Y answers there and gets no code")
        XCTAssertEqual(model.pairMessage, "A different device answers at \(lan). Nothing was added.")
    }

    func testAServerAlreadyInTheListIsMarkedAndDeniedAccessIsSaid() throws {
        let entry = SpeechServer(id: "known", name: "Box", addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([entry], keys: ["known": "vhk_old0001_oldSecretThatTheServerRevokes0123456"])
        let browser = FakeBrowser()
        let model = SpeechServersModel(store: app.store, keyStore: app.keys, thisMacName: "my-macbook", makeBrowser: { browser })
        model.startAdding()
        browser.changed?([FoundServer(serverID: serverX, name: "speech-box", platform: "linux", pairing: false,
                                      host: lan, port: 8788)], .ready)
        drain()
        XCTAssertEqual(model.found.first?.addedID, "known")
        model.pick(serverX)
        XCTAssertEqual(model.hostText, "", "Already added: no Add")
        browser.changed?([], .denied)
        drain()
        XCTAssertEqual(model.browseState, .denied)
        model.cancelEditing()
        XCTAssertNil(model.browseState)
        XCTAssertTrue(model.found.isEmpty)
        browser.changed?([FoundServer(serverID: serverY, name: "late", platform: nil, pairing: false)], .ready)
        drain()
        XCTAssertTrue(model.found.isEmpty, "a late answer after Cancel is dropped")
    }

    // MARK: The client

    func testThePairAnswersAreReadExactly() {
        func reply(_ status: Int, _ body: String) -> ServerPairAnswer {
            SpeechServerClient.pairAnswer(.init(status: status, contentType: "application/json", body: Data(body.utf8)))
        }
        XCTAssertEqual(reply(200, #"{"key":"vhk_a_b","key_name":"my-macbook","server_id":"\#(serverX.uppercased())"}"#),
                       .paired(ServerPairedKey(key: "vhk_a_b", keyName: "my-macbook", serverID: serverX)))
        XCTAssertEqual(reply(200, #"{"key":"vhk_a_b","key_name":"vhk_looks_like_a_secret"}"#),
                       .paired(ServerPairedKey(key: "vhk_a_b", keyName: nil, serverID: nil)))
        XCTAssertEqual(reply(200, #"{"key":""}"#), .lost, "a key that can't be one")
        XCTAssertEqual(reply(200, "not json"), .lost)
        XCTAssertEqual(reply(403, #"{"reason":"wrong_code","tries_left":2}"#), .wrongCode(triesLeft: 2))
        XCTAssertEqual(reply(403, String(decoding: PairingExchange.closedResponse.body, as: UTF8.self)), .closed)
        XCTAssertEqual(reply(403, #"{"error":"network_closed","network":"tailscale"}"#), .networkClosed(network: "tailscale"))
        XCTAssertEqual(reply(404, #"{"error":"not found"}"#), .notOffered)
        XCTAssertEqual(reply(500, #"{"error":"pairing_failed"}"#), .lost)
        XCTAssertEqual(reply(400, #"{"reason":"bad_body"}"#), .lost)
        XCTAssertFalse(String(describing: ServerPairedKey(key: "vhk_a_secret", keyName: "x", serverID: nil)).contains("vhk_"))
    }

    func testThePairOrderIsLocalNetworkFirstEachOnce() {
        XCTAssertEqual(SpeechServerConnect.pairOrder([tailnet, lan, "127.0.0.1", lan, "fd7a:115c:" + "a1e0::5", "nope"]),
                       [lan, tailnet, "fd7a:115c:" + "a1e0::5"])
    }
}

/// A store and keys over a `PathTestNetwork`, without the router.
final class PairBench {
    let suite = ThrowawayDefaults.newSuite("SpeechServerPairingTests")
    let defaults: RefusingDefaults
    let store: SpeechServerSettingsStore
    let keys: MemoryServerKeyStore
    let network: PathTestNetwork

    /// `storage`: `.memory` (the default) for a test that isn't about
    /// persistence and must not depend on the preferences daemon
    /// (`TestDefaults`, #16, #21, #29); `.platform` for one that is.
    init(network: PathTestNetwork, servers: [SpeechServer], keys: [String: String] = [:],
         storage: TestDefaults.Storage = .memory) throws {
        self.network = network
        self.keys = MemoryServerKeyStore(keys: keys)
        defaults = ThrowawayDefaults.open(suite) { RefusingDefaults(suite: $0, storage: storage) }
        store = SpeechServerSettingsStore(defaults: defaults, notifications: NotificationCenter())
        try store.save(SpeechServerSettings(location: .servers, servers: servers))
    }

    /// Set to run something while a key is being saved (`HookedKeyStore`).
    var hook: HookedKeyStore?

    /// What the code under test saves keys to: `keys`, or `hook` around it.
    var keyStore: ServerKeyStore { hook ?? keys }

    /// Off the main thread, as the pane and the control commands call it.
    var connect: OffMainConnect {
        let network = network
        return OffMainConnect(connect: SpeechServerConnect(store: store, keyStore: keyStore, dial: { network.dial($0, $1, $2) },
                                                           makeID: { "paired-1" }))
    }

    var saved: SpeechServer? { store.load().servers.first }
    var listBytes: Data? { defaults.data(forKey: SpeechServerSettingsStore.serversKey) }

    /// Checks that nothing reached the platform's preferences (in memory),
    /// then removes the suite (#34). Again: nothing.
    func close(file: StaticString = #filePath, line: UInt = #line) {
        if defaults.storage == .memory { defaults.checkNothingReachedThePlatform(file: file, line: line) }
        ThrowawayDefaults.remove(suite)
    }
}

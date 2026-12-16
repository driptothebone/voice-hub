import Foundation
import XCTest
@testable import VoiceCore

/// A key store that runs something while a key is being saved: another part
/// of the app acting (adding, removing, moving a server) while the Keychain
/// call takes its time.
final class HookedKeyStore: ServerKeyStore {
    let inner: MemoryServerKeyStore
    /// Runs once, at the start of the next `saveKey`.
    var onSave: (() -> Void)?
    /// Runs once, at the start of the next `loadKey`.
    var onLoad: (() -> Void)?

    init(_ inner: MemoryServerKeyStore) { self.inner = inner }

    func loadKey(server: String) throws -> String? {
        let hook = onLoad
        onLoad = nil
        hook?()
        return try inner.loadKey(server: server)
    }
    func saveKey(_ key: String, server: String) throws {
        let hook = onSave
        onSave = nil
        hook?()
        try inner.saveKey(key, server: server)
    }
    func deleteKey(server: String) throws { try inner.deleteKey(server: server) }
    func hasKey(server: String) -> Bool { inner.hasKey(server: server) }
}

/// A dial that stops the first keyless dials (the `/health` of a pairing)
/// until the test lets each one go.
final class DialGate {
    private let lock = NSLock()
    private var calls = 0
    let entered: [DispatchSemaphore]
    let release: [DispatchSemaphore]

    init(blocking count: Int) {
        entered = (0..<count).map { _ in DispatchSemaphore(value: 0) }
        release = (0..<count).map { _ in DispatchSemaphore(value: 0) }
    }

    func dial(_ network: PathTestNetwork) -> SpeechServerPaths.Dial {
        return { [self] endpoint, key, limits in
            if key == nil {
                lock.lock(); let number = calls; calls += 1; lock.unlock()
                if number < entered.count {
                    entered[number].signal()
                    _ = release[number].wait(timeout: .now() + 10)
                }
            }
            return network.dial(endpoint, key, limits)
        }
    }
}

/// Review pass 1 of PR #102 (issue #96): the check after pairing never sends
/// the new key to another device, Cancel stops a pairing and isolates what
/// it still reports, Pair again names the saved key, a first binding that
/// can't be written is not success, and pairing never overwrites another
/// edit of the list.
final class SpeechServerPairingSafetyTests: XCTestCase {
    private let serverX = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private let serverY = "0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d"
    private let lan = "192" + ".168.1.10"
    private let tailnet = "100.64.0.5"
    private let code = "K7QM2XFD"
    private let oldKey = "vhk_old0001_oldSecretThatTheServerRevokes0123456"

    private var network: PathTestNetwork!
    private var bench: PairBench!

    override func setUpWithError() throws {
        network = try PathTestNetwork()
    }

    override func tearDown() {
        bench?.close()
        network?.stop()
    }

    // MARK: Helpers

    /// Server X at `hosts`, waiting for `code`, reporting both addresses.
    @discardableResult
    private func serverWaiting(at hosts: [String]? = nil) throws -> FakeVoiceHub {
        let hub = try FakeVoiceHub(id: serverX, acceptedKey: nil)
        hub.pairingCode = code
        hub.reportedAddresses = [(lan, "lan"), (tailnet, "tailscale")]
        for host in hosts ?? [lan, tailnet] { network.place(hub, at: host) }
        return hub
    }

    private func start(_ servers: [SpeechServer] = [], keys: [String: String] = [:],
                       storage: TestDefaults.Storage = .platform) throws -> PairBench {
        bench = try PairBench(network: network, servers: servers, keys: keys, storage: storage)
        return bench
    }

    private func link(_ addresses: [String]? = nil) -> SpeechServerConnect.PairTarget {
        .init(addresses: addresses ?? [tailnet, lan], port: SpeechServer.defaultPort, serverID: serverX, typed: false)
    }

    private func model(_ app: PairBench, gate: DialGate? = nil, thisMacName: String = "my-macbook") -> SpeechServersModel {
        let network = network!
        let dial: SpeechServerPaths.Dial = gate?.dial(network) ?? { network.dial($0, $1, $2) }
        return SpeechServersModel(store: app.store, keyStore: app.keyStore,
                                  makeService: { network.dial($0, $1, .standard) },
                                  dial: dial, thisMacName: thisMacName)
    }

    private func linkURL() -> URL {
        let server = VoiceAppState.ServerSelf(id: serverX, name: "speech-box", platform: "linux", version: nil)
        let text = PairingLink.make(code: "K7QM-2XFD", server: server, port: SpeechServer.defaultPort,
                                    addresses: [lan, tailnet].map { ($0, ClientNetworkKind.classify($0) ?? .lan) })
        return URL(string: text)!
    }

    /// Runs the main queue until `done` or the time is up.
    private func waitUntil(_ seconds: TimeInterval = 10, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The exchange is over and the row's check answered.
    private func settled(_ model: SpeechServersModel) -> Bool {
        !model.isPairing && !model.rows.isEmpty
            && model.rows.allSatisfy { $0.light != .checking && $0.light != .notChecked }
    }

    private func isReady(_ light: ServerLight) -> Bool {
        if case .ready = light { return true }
        return false
    }

    // MARK: 1. The check after pairing never sends the key to another device

    /// Pairing skips the LAN address that answers as another server and
    /// reaches X over Tailscale; X then reports that LAN address too, so it
    /// is the saved entry's first address. The check that follows must not
    /// take it on trust and hand the new key to the device there.
    func testTheCheckAfterPairingNeverSendsTheNewKeyToAnotherDeviceAtALearnedAddress() throws {
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        network.place(other, at: lan)
        let right = try serverWaiting(at: [tailnet])
        let app = try start()
        let model = model(app)
        model.openLink(linkURL())
        model.connect()
        waitUntil { settled(model) }

        XCTAssertEqual(app.saved?.serverID, serverX, "paired with X over Tailscale")
        XCTAssertEqual(app.saved?.addresses.first?.host, lan, "the saved first address is the one another device answers on")
        XCTAssertTrue(other.keyed.isEmpty, "the new key was sent to another device: \(other.log)")
        XCTAssertTrue(other.requests.allSatisfy { $0.headers["authorization"] == nil })
        XCTAssertTrue(right.keyed.contains("GET /voices"), "the check ran against the right server")
        XCTAssertTrue(isReady(model.rows[0].light), "\(model.rows[0].light)")
    }

    /// Later checks of a bound entry, not only the one after pairing.
    func testLaterChecksOfABoundServerOnlyKeyTheAddressThatAnswersAsIt() throws {
        let other = try FakeVoiceHub(id: serverY, acceptedKey: nil)
        network.place(other, at: lan)
        let right = try FakeVoiceHub(id: serverX, acceptedKey: oldKey)
        right.reportedAddresses = [(lan, "lan"), (tailnet, "tailscale")]
        network.place(right, at: tailnet)
        let entry = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server),
                                             ServerAddressRecord(host: tailnet, network: .tailscale, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([entry], keys: ["known": oldKey])
        let model = model(app)
        model.recheck("known")
        waitUntil { settled(model) }
        XCTAssertTrue(isReady(model.rows[0].light), "\(model.rows[0].light)")
        XCTAssertTrue(other.keyed.isEmpty, "\(other.log)")
        XCTAssertTrue(right.keyed.contains("GET /voices"))

        // Only the other device answers: it is a server that can't be reached, not a place for the key.
        right.up = false
        model.recheck("known")
        waitUntil { settled(model) }
        if case .offline = model.rows[0].light {} else { XCTFail("\(model.rows[0].light)") }
        XCTAssertTrue(other.keyed.isEmpty, "\(other.log)")
    }

    // MARK: 2. Cancel stops a pairing and isolates what it still reports

    /// Cancel while the keyless `/health` is still out: when it is released,
    /// the code is not sent and nothing is saved.
    func testCancellingWhileTheServerIsBeingAskedSendsNoCodeAndSavesNothing() throws {
        let hub = try serverWaiting()
        let app = try start()
        let gate = DialGate(blocking: 1)
        let model = model(app, gate: gate)
        model.openLink(linkURL())
        model.connect()
        XCTAssertEqual(gate.entered[0].wait(timeout: .now() + 5), .success, "the exchange reached the server")
        model.cancelEditing()
        gate.release[0].signal()
        pump(0.5)

        XCTAssertFalse(hub.log.contains("POST /pair"), "the code was sent after Cancel: \(hub.log)")
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertFalse(model.isPairing)
        XCTAssertFalse(model.isEditing)
        XCTAssertNil(model.pairMessage)
        XCTAssertNil(model.notice, "nothing was sent: nothing to revoke")
        XCTAssertTrue(model.rows.isEmpty)
    }

    /// Cancel attempt A, start B, let A's late answer arrive: B's form (its
    /// busy state, its words, its held key) is B's alone.
    func testALateAnswerOfACancelledAttemptNeverTouchesTheNextForm() throws {
        let hub = try serverWaiting()
        let app = try start()
        app.keys.failure = .keychain(status: -25293)
        let gate = DialGate(blocking: 2)
        let model = model(app, gate: gate)

        model.openLink(linkURL()) // A
        model.connect()
        XCTAssertEqual(gate.entered[0].wait(timeout: .now() + 5), .success)
        model.cancelEditing()
        model.openLink(linkURL()) // B
        model.connect()
        XCTAssertEqual(gate.entered[1].wait(timeout: .now() + 5), .success)
        XCTAssertTrue(model.isPairing)

        gate.release[0].signal() // A's answer comes in while B waits
        pump(0.5)
        XCTAssertTrue(model.isPairing, "A's answer ended B's exchange")
        XCTAssertFalse(model.hasPendingKey, "A's key was installed in B's form")
        XCTAssertEqual(model.pairMessage, "Checking speech-box…")

        gate.release[1].signal()
        waitUntil { !model.isPairing }
        XCTAssertTrue(model.hasPendingKey, "B's own answer: the Keychain refusal")
        XCTAssertEqual(model.pairMessage, "Couldn't save the key in this Mac's Keychain. Nothing was added. Connect tries again.")
        XCTAssertEqual(hub.log.filter { $0 == "POST /pair" }.count, 1, "one code was sent: B's")
    }

    func testCancellingBeforeTheCodeIsSentSendsNothing() throws {
        let hub = try serverWaiting()
        let app = try start()
        let outcome = app.connect.pair(link(), code: code, isCancelled: { hub.log.contains("GET /health") })
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(hub.log, ["GET /health"])
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
    }

    /// A code that was sent can't be unsent: the key it made is named, and
    /// nothing is saved or sent with it.
    func testCancellingAfterTheCodeWasUsedSavesNothingAndNamesTheKeyLeftThere() throws {
        let hub = try serverWaiting()
        let app = try start()
        let outcome = app.connect.pair(link(), code: code, isCancelled: { hub.log.contains("POST /pair") })
        XCTAssertEqual(outcome, .abandoned(keyName: "my-macbook"))
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertTrue(hub.keyed.isEmpty, "the key made is not used any more: \(hub.log)")
    }

    func testCancellingBeforeAHeldKeyIsSavedAgainSavesNothing() throws {
        let hub = try serverWaiting()
        let app = try start()
        app.keys.failure = .keychain(status: -25293)
        guard case .notSaved(let pending) = app.connect.pair(link(), code: code) else { return XCTFail("not held") }
        app.keys.failure = nil
        let sent = hub.log.count
        XCTAssertEqual(app.connect.save(pending, isCancelled: { true }), .abandoned(keyName: "my-macbook"))
        XCTAssertNil(app.saved)
        XCTAssertTrue(app.keys.keys.isEmpty)
        XCTAssertEqual(hub.log.count, sent)
    }

    // MARK: 3. Pair again names the saved key

    func testPairAgainReplacesTheSavedKeyNotAKeyNamedAfterTheMacsCurrentName() throws {
        let hub = try serverWaiting()
        hub.pairedKeyName = "studio-mac"
        hub.acceptedKey = oldKey
        let entry = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "studio-mac")
        let app = try start([entry], keys: ["known": oldKey])
        // The Mac was renamed since: its current name is not the key's name.
        let model = model(app, thisMacName: "renamed-mac")
        model.startPairingAgain("known")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair studio-mac")
        model.codeText = "K7QM-2XF"
        model.connect()
        XCTAssertEqual(model.pairMessage, "Type the 8-character code that voice-hub --yes pair studio-mac shows.")

        // Following the command replaces the key named like that: the old key stops working.
        XCTAssertEqual(hub.pairedKeyName, "studio-mac")
        model.codeText = code
        model.connect()
        waitUntil { settled(model) }
        XCTAssertEqual(app.keys.savedKey(of: "known", in: app.store), hub.pairedKey)
        XCTAssertEqual(app.keys.keys.count, 1)
        XCTAssertEqual(hub.acceptedKey, hub.pairedKey)
        XCTAssertNotEqual(hub.acceptedKey, oldKey, "the original key no longer works")
    }

    func testPairAgainFallsBackToThisMacsNameOnlyWhenTheSavedKeyNameIsUnknown() throws {
        let legacy = SpeechServer(id: "legacy", name: "Old", host: lan)
        let named = SpeechServer(id: "named", name: "Box",
                                 addresses: [ServerAddressRecord(host: tailnet, network: .tailscale, source: .server)],
                                 serverID: serverX, keyName: "custom-label")
        let app = try start([legacy, named], keys: ["legacy": oldKey, "named": oldKey])
        let model = model(app, thisMacName: "renamed-mac")
        model.startAdding()
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair renamed-mac", "a new device is named after this Mac")
        model.startPairingAgain("legacy")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair renamed-mac", "no saved key name: this Mac's")
        model.startPairingAgain("named")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair custom-label")
        model.cancelEditing()

        // The same server found again, already added: the replacement is named like the saved key.
        try serverWaiting()
        model.openLink(linkURL())
        model.connect()
        waitUntil { model.confirmReplaceID != nil }
        XCTAssertEqual(model.confirmReplaceID, "named")
        XCTAssertEqual(model.pairCommand, "voice-hub --yes pair custom-label")
    }

    // MARK: 4. Pair again is not success while the first binding can't be written

    func testPairAgainOnAnOlderServersEntryIsNotSuccessWhileTheBindingCantBeWritten() throws {
        let hub = try serverWaiting()
        let legacy = SpeechServer(id: "legacy", name: "", host: lan)
        let app = try start([legacy], keys: ["legacy": oldKey])
        app.defaults.refuseList = true
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: false)
        let outcome = app.connect.pair(target, code: code, replacing: "legacy")
        guard case .notSaved(let pending) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertNil(app.saved?.serverID, "nothing was bound")
        XCTAssertEqual(pending.replacing, "legacy")
        for text in [String(describing: outcome), String(reflecting: outcome)] { XCTAssertFalse(text.contains("vhk_"), text) }

        // One more try asks the server nothing and binds.
        app.defaults.refuseList = false
        let sent = hub.log.count
        XCTAssertEqual(app.connect.save(pending), .pairedAgain(id: "legacy"))
        XCTAssertEqual(hub.log.count, sent)
        XCTAssertEqual(app.saved?.serverID, serverX)
        XCTAssertEqual(app.keys.savedKey(of: "legacy", in: app.store), hub.pairedKey)
        XCTAssertEqual(app.keys.items(of: "legacy").count, 1)
    }

    func testTheFormStaysOpenWithTheKeyHeldWhenTheBindingCantBeWritten() throws {
        try assertTheFormStaysOpenUntilTheBindingIsWritten()
    }

    /// #16: under load in CI the second Connect sometimes never saved,
    /// because the preferences daemon didn't keep the list it wrote. The
    /// test's preferences live only in memory, so a daemon that loses that
    /// list can't change the result.
    func testTheSecondConnectSavesTheBindingWhateverThePreferencesDaemonKeeps() throws {
        try assertTheFormStaysOpenUntilTheBindingIsWritten(daemonLosesTheWrittenList: true)
    }

    /// `daemonLosesTheWrittenList`: right after the second Connect writes the
    /// list, the platform's preferences for this suite (another object over
    /// the same name, not the bench's) lose it again, before the write is
    /// read back and checked.
    private func assertTheFormStaysOpenUntilTheBindingIsWritten(daemonLosesTheWrittenList: Bool = false) throws {
        let hub = try serverWaiting()
        let legacy = SpeechServer(id: "legacy", name: "Old", host: lan)
        let app = try start([legacy], keys: ["legacy": oldKey], storage: .memory)
        let platform = ThrowawayDefaults.open(app.suite)
        let drop = DropOnce()
        app.defaults.onListRead = { [weak defaults = app.defaults] in
            guard let defaults, drop.fires(listWrites: defaults.listWrites) else { return }
            platform.removeObject(forKey: SpeechServerSettingsStore.serversKey)
        }
        let model = model(app)
        app.defaults.refuseList = true
        model.startPairingAgain("legacy")
        model.codeText = code
        model.connect()
        waitUntil { !model.isPairing }
        XCTAssertTrue(model.isEditing, "no success: the form stays")
        XCTAssertTrue(model.hasPendingKey)
        XCTAssertEqual(model.pairMessage, "Couldn't save the key in this Mac's Keychain. Nothing was added. Connect tries again.")
        XCTAssertNil(app.saved?.serverID)

        app.defaults.refuseList = false
        if daemonLosesTheWrittenList { drop.arm(afterListWrites: app.defaults.listWrites) }
        model.connect()
        waitUntil { settled(model) }
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(app.saved?.serverID, serverX)
        XCTAssertEqual(hub.log.filter { $0 == "POST /pair" }.count, 1, "the code was used once")
        XCTAssertEqual(drop.fired, daemonLosesTheWrittenList, "the second Connect read its list back")
        XCTAssertNil(platform.object(forKey: SpeechServerSettingsStore.serversKey),
                     "nothing of this test goes through the preferences daemon")
    }

    // MARK: 5. Pairing never overwrites another edit of the list

    private func edit(_ app: PairBench, _ change: @escaping (inout SpeechServerSettings) -> Void) -> () -> Void {
        return {
            var settings = app.store.load()
            change(&settings)
            try? app.store.save(settings)
        }
    }

    func testANewServerIsAddedToTheListAsItIsWhenAnotherEditCameDuringTheKeychainSave() throws {
        try serverWaiting()
        let app = try start([SpeechServer(id: "first", name: "First", host: "198.51.100.9")])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        hooked.onSave = edit(app) { $0.upsert(SpeechServer(id: "second", name: "Second", host: "198.51.100.10")) }
        XCTAssertEqual(app.connect.pair(link(), code: code), .added(id: "paired-1"))
        XCTAssertEqual(app.store.load().servers.map(\.id), ["first", "second", "paired-1"], "the other server was erased")
        XCTAssertEqual(app.keys.keys["paired-1"], "vhk_paired01_keyFromAPairingCodeForTests0123456789")
    }

    func testPairAgainKeepsAddedRemovedAndMovedServersOfAnotherEdit() throws {
        let hub = try serverWaiting()
        let known = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .typed)], keyName: nil)
        let app = try start([known, SpeechServer(id: "a", host: "198.51.100.9"), SpeechServer(id: "b", host: "198.51.100.10")],
                            keys: ["known": oldKey])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        hooked.onSave = edit(app) {
            $0.remove(id: "b")
            $0.upsert(SpeechServer(id: "c", host: "198.51.100.11"))
            $0.move(id: "known", by: 1)
        }
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: false)
        XCTAssertEqual(app.connect.pair(target, code: code, replacing: "known"), .pairedAgain(id: "known"))
        let saved = app.store.load()
        XCTAssertEqual(saved.servers.map(\.id), ["a", "known", "c"], "removed one came back, added one lost or order undone")
        XCTAssertEqual(saved.server(id: "known")?.serverID, serverX, "the pairing's own change is there")
        XCTAssertEqual(app.keys.savedKey(of: "known", in: app.store), hub.pairedKey)
        XCTAssertEqual(app.keys.items(of: "known").count, 1)
    }

    func testPairAgainDoesNotBringBackAServerRemovedWhileItsKeyWasBeingSaved() throws {
        try serverWaiting()
        let known = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([known, SpeechServer(id: "a", host: "198.51.100.9")], keys: ["known": oldKey])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        hooked.onSave = { [app] in
            // What `remove` does: the key, then the list entry.
            try? app.keys.deleteKey(server: "known")
            var settings = app.store.load()
            settings.remove(id: "known")
            try? app.store.save(settings)
        }
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: serverX, typed: false)
        XCTAssertEqual(app.connect.pair(target, code: code, replacing: "known"), .unfinished)
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a"], "the removed server came back")
        XCTAssertNil(app.keys.keys["known"], "a key is left for a server that is gone")
    }

    func testAServerAddedForTheSameDeviceMeanwhileIsNotErasedAndNothingIsLeftBehind() throws {
        try serverWaiting()
        let app = try start()
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        let twin = SpeechServer(id: "twin", name: "Twin",
                                addresses: [ServerAddressRecord(host: lan, network: .lan, source: .typed)], serverID: serverX)
        hooked.onSave = edit(app) { $0.upsert(twin) }
        XCTAssertEqual(app.connect.pair(link(), code: code), .sameServer(entryID: "twin"))
        XCTAssertEqual(app.store.load().servers.map(\.id), ["twin"])
        XCTAssertNil(app.keys.keys["paired-1"], "no entry carries this key")
    }

    /// The write itself: refused, writing nothing, when the saved list is no
    /// longer the one the change was made from.
    func testACommitFromAnOlderListIsRefusedAndWritesNothing() throws {
        let app = try start([SpeechServer(id: "a", host: "198.51.100.9")])
        let base = app.store.load()
        var theirs = base
        theirs.upsert(SpeechServer(id: "b", host: "198.51.100.10"))
        try app.store.save(theirs)
        var mine = base
        mine.upsert(SpeechServer(id: "c", host: "198.51.100.11"))
        XCTAssertThrowsError(try app.store.commit(mine, ifSavedIs: base)) {
            XCTAssertEqual($0 as? ServerSettingsError, .changed)
        }
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a", "b"])
        var again = app.store.load()
        again.upsert(SpeechServer(id: "c", host: "198.51.100.11"))
        XCTAssertNoThrow(try app.store.commit(again, ifSavedIs: app.store.load()))
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a", "b", "c"])
    }

    // MARK: 6. Cancel while the Keychain save is out (review pass 2)

    /// What the form's Cancel does while the blocking Keychain call runs on the
    /// background queue: it runs on main, before the key is written, and then
    /// lets the save return.
    private func cancelOnMain(_ model: SpeechServersModel) -> () -> Void {
        return { DispatchQueue.main.sync { model.cancelEditing() } }
    }

    private func assertKeyNotKeptNotice(_ model: SpeechServersModel, file: StaticString = #filePath, line: UInt = #line) {
        let notice = model.notice ?? ""
        XCTAssertTrue(notice.contains("made a key for my-macbook that this Mac didn't keep"), notice, file: file, line: line)
        XCTAssertTrue(notice.contains("voice-hub --yes keys revoke my-macbook"), notice, file: file, line: line)
    }

    func testCancelDuringTheKeychainSaveOfANewServerAddsNothingAndLeavesNoKey() throws {
        let hub = try serverWaiting()
        let app = try start()
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        let model = model(app)
        hooked.onSave = cancelOnMain(model)
        model.openLink(linkURL())
        model.connect()
        waitUntil(5) { model.notice != nil || !model.rows.isEmpty }
        pump(0.3)

        XCTAssertEqual(hub.log.filter { $0 == "POST /pair" }.count, 1, "the code was used once")
        XCTAssertTrue(app.store.load().servers.isEmpty, "a cancelled Add added a server: \(app.store.load().servers.map(\.id))")
        XCTAssertTrue(app.keys.keys.isEmpty, "the key this Add wrote was left behind")
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertFalse(model.isPairing)
        XCTAssertFalse(model.isEditing)
        assertKeyNotKeptNotice(model)
    }

    func testCancelDuringTheKeychainSaveOfPairAgainOnAnUnboundEntryCommitsNoBindingAndKeepsTheOldKey() throws {
        let hub = try serverWaiting()
        let legacy = SpeechServer(id: "legacy", name: "Old", host: lan)
        let app = try start([legacy], keys: ["legacy": oldKey])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        let model = model(app)
        let before = app.listBytes
        hooked.onSave = cancelOnMain(model)
        model.startPairingAgain("legacy")
        model.codeText = code
        model.connect()
        waitUntil(5) { model.notice != nil || app.saved?.serverID != nil }
        pump(0.3)

        XCTAssertEqual(hub.log.filter { $0 == "POST /pair" }.count, 1)
        XCTAssertNil(app.saved?.serverID, "a cancelled Pair again committed its binding")
        XCTAssertEqual(app.listBytes, before, "the list was written")
        XCTAssertEqual(app.keys.keys, ["legacy": oldKey], "the key this operation wrote is gone; the one before it is as it was")
        assertKeyNotKeptNotice(model)
    }

    func testCancelDuringTheKeychainSaveOfPairAgainOnABoundEntryWritesNothing() throws {
        let hub = try serverWaiting()
        hub.acceptedKey = oldKey
        let known = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([known], keys: ["known": oldKey])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        let model = model(app)
        let before = app.listBytes
        hooked.onSave = cancelOnMain(model)
        model.startPairingAgain("known")
        model.codeText = code
        model.connect()
        waitUntil(5) { model.notice != nil }
        pump(0.3)

        XCTAssertEqual(app.listBytes, before, "the list was written")
        XCTAssertEqual(app.keys.keys, ["known": oldKey], "the new key stayed in the entry's item")
        assertKeyNotKeptNotice(model)
    }

    /// The retry boundary: the list changes between the read and the write, so
    /// the write is refused and made again; Cancel arrives in between.
    func testCancelBeforeAListCommitRetryOfANewServerAddsNothing() throws {
        try serverWaiting()
        let app = try start([SpeechServer(id: "first", name: "First", host: "198.51.100.9")])
        let other = edit(app) { $0.upsert(SpeechServer(id: "second", name: "Second", host: "198.51.100.10")) }
        var polls = 0
        let outcome = app.connect.pair(link(), code: code, isCancelled: {
            guard app.keys.keys["paired-1"] != nil else { return false } // only once the key is saved
            polls += 1
            if polls == 1 { other(); return false } // the first write finds the list changed
            return true // Cancel, before the write is made again
        })
        XCTAssertEqual(outcome, .abandoned(keyName: "my-macbook"))
        XCTAssertEqual(app.store.load().servers.map(\.id), ["first", "second"], "a cancelled Add was committed on retry")
        XCTAssertNil(app.keys.keys["paired-1"], "the key this Add wrote was left behind")
    }

    func testCancelBeforeAListCommitRetryOfPairAgainCommitsNoBinding() throws {
        let hub = try serverWaiting()
        let legacy = SpeechServer(id: "legacy", name: "Old", host: lan)
        let app = try start([legacy], keys: ["legacy": oldKey])
        let other = edit(app) { $0.upsert(SpeechServer(id: "other", name: "Other", host: "198.51.100.10")) }
        var polls = 0
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: nil, typed: false)
        let outcome = app.connect.pair(target, code: code, replacing: "legacy", isCancelled: {
            guard app.keys.keys.count > 1 else { return false } // only once the new key is saved (in its new item)
            polls += 1
            if polls == 1 { other(); return false }
            return true
        })
        XCTAssertEqual(outcome, .abandoned(keyName: "my-macbook"))
        let saved = app.store.load()
        XCTAssertEqual(saved.servers.map(\.id), ["legacy", "other"])
        XCTAssertNil(saved.server(id: "legacy")?.serverID, "a cancelled Pair again committed its binding on retry")
        XCTAssertEqual(app.keys.keys, ["legacy": oldKey], "the new item is gone, the old one untouched")
        XCTAssertNotEqual(app.keys.savedKey(of: "legacy", in: app.store), hub.pairedKey)
    }

    /// Cancelled, and the entry was removed while its key was being saved: its
    /// old key is not brought back either.
    func testCancelledPairAgainOfAnEntryRemovedMeanwhileLeavesNoKeyForIt() throws {
        try serverWaiting()
        let known = SpeechServer(id: "known", name: "Box",
                                 addresses: [ServerAddressRecord(host: lan, network: .lan, source: .server)],
                                 serverID: serverX, keyName: "my-macbook")
        let app = try start([known, SpeechServer(id: "a", host: "198.51.100.9")], keys: ["known": oldKey])
        let hooked = HookedKeyStore(app.keys)
        app.hook = hooked
        var cancelled = false
        hooked.onSave = { [app] in
            cancelled = true
            try? app.keys.deleteKey(server: "known")
            var settings = app.store.load()
            settings.remove(id: "known")
            try? app.store.save(settings)
        }
        let target = SpeechServerConnect.PairTarget(addresses: [lan], port: SpeechServer.defaultPort, serverID: serverX, typed: false)
        let outcome = app.connect.pair(target, code: code, replacing: "known", isCancelled: { cancelled })
        XCTAssertEqual(outcome, .abandoned(keyName: "my-macbook"))
        XCTAssertEqual(app.store.load().servers.map(\.id), ["a"])
        XCTAssertNil(app.keys.keys["known"], "a key is left for a server that is gone")
    }
}

/// Fires once: at the first read of the server list after `arm` saw the
/// list written again (#16). Locked: the list is read from several threads.
private final class DropOnce {
    private let lock = NSLock()
    private var armedAt: Int?
    private var done = false

    func arm(afterListWrites writes: Int) { lock.lock(); armedAt = writes; lock.unlock() }

    func fires(listWrites: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !done, let armedAt, listWrites > armedAt else { return false }
        done = true
        return true
    }

    var fired: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

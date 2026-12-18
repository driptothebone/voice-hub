import XCTest
@testable import VoiceCore

/// Settings > Models > Speech engine: the engine choice, the list of speech
/// servers, Connect and each server's light (issues #54, #80). Servers are
/// fake services; the key store is in memory.
final class SpeechServersModelTests: XCTestCase {
    private let key = "vhk_test0054_fakeSecretForTestsOnly0123456789"
    private let otherKey = "vhk_other080_secondServersSecret987654321"
    private var suiteName = ""
    private var defaults: TestDefaults!
    private var keys: MemoryServerKeyStore!
    /// The answering service per address; `fallback` for any other.
    private var services: [String: ScriptedServerService] = [:]
    private var fallback: ScriptedServerService!
    private var made: [(endpoint: ServerEndpoint, key: String)] = []
    private var forgotten: [String] = []
    private let madeLock = NSLock()

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServersModelTests") { TestDefaults(suite: $0, storage: .memory) }
        suiteName = throwaway.suite
        defaults = throwaway.defaults
        keys = MemoryServerKeyStore()
        fallback = ScriptedServerService()
        services = [:]
        made = []
        forgotten = []
    }

    override func tearDown() {
        fallback.release()
        services.values.forEach { $0.release() }
        assertNothingReachedThePlatform(defaults)
        defaults = nil
        ThrowawayDefaults.remove(suiteName)
        super.tearDown()
    }

    private var store: SpeechServerSettingsStore { SpeechServerSettingsStore(defaults: defaults) }

    private func makeModel() -> SpeechServersModel {
        SpeechServersModel(store: store, keyStore: keys, makeService: { [unowned self] endpoint, key in
            madeLock.lock(); defer { madeLock.unlock() }
            made.append((endpoint, key))
            return services[endpoint.host] ?? fallback
        }, forgetCounts: { [unowned self] in forgotten.append($0) })
    }

    private var madeKeys: [String] { madeLock.lock(); defer { madeLock.unlock() }; return made.map(\.key) }

    /// Runs the main queue until no light is `.checking`.
    private func settle(_ model: SpeechServersModel, timeout: TimeInterval = 5,
                        file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while model.isChecking, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(model.isChecking, "the probe did not finish", file: file, line: line)
    }

    private func drain(_ seconds: TimeInterval = 0.3) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Opens the add form, picks Use a key instead (#96: a code is the
    /// default) and types into it.
    private func add(_ model: SpeechServersModel, name: String = "", host: String = "100.64.0.7", port: String = "8788",
                     key typed: String? = nil) {
        model.startAdding()
        model.useKeyInstead()
        model.nameText = name
        model.hostText = host
        model.portText = port
        model.keyText = typed ?? key
    }

    private func saved(_ id: String, name: String = "", host: String, port: Int = 8788, key: String? = nil) throws -> SpeechServer {
        let server = SpeechServer(id: id, name: name, host: host, port: port)
        if let key { try keys.saveKey(key, server: id) }
        return server
    }

    private static let fullHealth = ServerHealth(status: "ok", version: nil, whisper: true, kokoro: true, piper: false)
    private static let ready = ServerLight.ready(ServerEngines(whisper: true, kokoro: true, piper: false))

    // MARK: Engine choice

    func testAFreshInstallRunsOnThisMacWithAnEmptyList() {
        let model = makeModel()
        XCTAssertEqual(model.location, .thisMac)
        XCTAssertEqual(model.rows, [])
        XCTAssertFalse(model.isEditing)
        XCTAssertTrue(model.canAdd)
    }

    func testChoosingTheServersIsSavedAtOnceAndChecksOnlyThoseSetUp() throws {
        try store.save(SpeechServerSettings(location: .thisMac, servers: [
            try saved("a", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2"),
        ]))
        let model = makeModel()
        XCTAssertEqual(model.rows.map(\.light), [.notChecked, .notSetUp])
        model.setLocation(.servers)
        XCTAssertEqual(model.row("a")?.light, .checking, "the pane shows the choice at once")
        XCTAssertEqual(model.row("b")?.light, .notSetUp, "no token: nothing to check")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().location, .servers)
        settle(model)
        XCTAssertEqual(model.row("a")?.light, Self.ready)
        XCTAssertEqual(madeKeys, [key])

        model.setLocation(.thisMac)
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().location, .thisMac)
        XCTAssertEqual(model.row("a")?.light, .notChecked)
        XCTAssertEqual(store.load().servers.map(\.id), ["a", "b"], "the list and tokens stay")
        XCTAssertEqual(try keys.loadKey(server: "a"), key)
    }

    // MARK: Connect (add)

    func testConnectAddsANamedServerSavesItsTokenAndShowsReady() throws {
        fallback.healthAnswer = .success(ServerHealth(status: "ok", version: nil, whisper: true, kokoro: true, piper: false,
                                                      name: "studio-linux"))
        let model = makeModel()
        add(model, name: " Studio ", host: " 100.64.0.7 ", port: "18788", key: "  \(key) ")
        model.connect()
        XCTAssertTrue(model.waitForSaves())

        XCTAssertNil(model.formError)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.keyText, "", "the typed token leaves the field as soon as it is saved")
        let settings = store.load()
        XCTAssertEqual(settings.location, .servers, "connecting a server chooses the servers")
        let server = try XCTUnwrap(settings.servers.first)
        XCTAssertEqual(settings.servers.count, 1)
        XCTAssertEqual(server.name, "Studio")
        XCTAssertEqual(server.host, "100.64.0.7")
        XCTAssertEqual(server.port, 18788)
        XCTAssertFalse(server.id.isEmpty)
        XCTAssertEqual(try keys.loadKey(server: server.id), key)
        XCTAssertEqual(model.rows.first?.light, .checking)
        XCTAssertEqual(model.rows.first?.hasKey, true)

        settle(model)
        XCTAssertEqual(model.rows.first?.light, Self.ready)
        XCTAssertEqual(fallback.calls, ["health", "voices", "stt-access"], "both scopes are checked")
        XCTAssertEqual(made.map(\.endpoint), [ServerEndpoint(host: "100.64.0.7", port: 18788)!])
        XCTAssertEqual(store.load().servers.first?.reportedName, "studio-linux", "the server's own name is kept")
        XCTAssertEqual(model.rows.first?.server.displayName, "Studio", "the user's name wins")
    }

    func testAServerWithoutAUserNameIsNamedAfterWhatItReports() {
        fallback.healthAnswer = .success(ServerHealth(status: "ok", version: nil, whisper: true, kokoro: true, piper: false,
                                                      name: "laptop"))
        let model = makeModel()
        add(model)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.rows.first?.server.displayName, "100.64.0.7", "until the server answers")
        settle(model)
        drain()
        XCTAssertEqual(model.rows.first?.server.displayName, "laptop")
        XCTAssertEqual(model.rows.first?.light, Self.ready, "saving the reported name keeps the light")
    }

    func testAnyNumberOfServersCanBeAddedEachWithItsOwnToken() throws {
        services["100.64.0.1"] = ScriptedServerService()
        services["100.64.0.2"] = ScriptedServerService()
        let model = makeModel()
        add(model, name: "One", host: "100.64.0.1", key: key)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        add(model, name: "Two", host: "100.64.0.2", key: otherKey)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        settle(model)
        XCTAssertEqual(model.rows.map(\.server.name), ["One", "Two"], "a new server goes last")
        let ids = model.rows.map(\.id)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(try keys.loadKey(server: ids[0]), key)
        XCTAssertEqual(try keys.loadKey(server: ids[1]), otherKey)
        XCTAssertEqual(Set(madeKeys), [key, otherKey])
        XCTAssertEqual(model.rows.map(\.light), [Self.ready, Self.ready])
    }

    func testTheListHasALimit() throws {
        let full = (0..<SpeechServerSettings.maximumServers).map { SpeechServer(id: "s\($0)", host: "100.64.0.1") }
        try store.save(SpeechServerSettings(location: .servers, servers: full))
        let model = makeModel()
        XCTAssertFalse(model.canAdd)
        model.startAdding()
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.formError, .tooManyServers)
    }

    func testConnectShowsOfflineAndBadKeyAndTheTTSOnlyToken() {
        let model = makeModel()
        add(model)
        fallback.healthAnswer = .failure(.timeout)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        settle(model)
        let id = model.rows[0].id
        XCTAssertEqual(model.row(id)?.light, .offline(.timeout))

        fallback.healthAnswer = .success(Self.fullHealth)
        fallback.voicesAnswer = .failure(.unauthorized(reason: "revoked_key"))
        model.recheck(id)
        settle(model)
        XCTAssertEqual(model.row(id)?.light, .badKey(.revoked))

        fallback.voicesAnswer = .success(ServerVoiceList(engine: "kokoro", defaultVoice: nil, voices: []))
        fallback.sttAccessAnswer = .failure(.forbidden(reason: "missing_scope"))
        model.recheck(id)
        settle(model)
        XCTAssertEqual(model.row(id)?.light, .badKey(.missingScope), "a token that can only read aloud is a bad key")
    }

    func testConnectWithAWrongValueSavesNothing() throws {
        let model = makeModel()
        let before = store.load()
        let cases: [(host: String, port: String, key: String, error: ServerFormError)] = [
            ("", "8788", key, .missingHost),
            ("studio.local", "8788", key, .invalidHost),
            ("100.64.0.7", "80", key, .invalidPort),
            ("100.64.0.7", "8788", "", .missingKey),
            ("100.64.0.7", "8788", "vhk_with space", .invalidKey),
        ]
        for item in cases {
            add(model, host: item.host, port: item.port, key: item.key)
            model.connect()
            XCTAssertTrue(model.waitForSaves())
            XCTAssertEqual(model.formError, item.error, item.host + item.port)
            XCTAssertTrue(model.isEditing, "the form stays open to fix it")
            XCTAssertEqual(store.load(), before)
            XCTAssertTrue(keys.keys.isEmpty)
        }
        XCTAssertTrue(fallback.calls.isEmpty)
        XCTAssertEqual(model.keyText, "", "a token that can never work is not kept, even masked")
    }

    func testEditingAFieldClearsTheFormError() {
        let model = makeModel()
        add(model, host: "studio.local")
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.formError, .invalidHost)
        XCTAssertEqual(model.keyText, key, "a good token stays typed while the address is fixed")
        model.hostText = "100.64.0.7"
        XCTAssertNil(model.formError)
    }

    func testAKeychainFailureSavesNoServer() {
        keys.failure = .keychain(status: -25308)
        let model = makeModel()
        add(model)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.formError, .keychainFailed)
        XCTAssertEqual(store.load().servers, [])
        XCTAssertTrue(fallback.calls.isEmpty)
    }

    func testCancelLeavesEverythingAsItWas() {
        let model = makeModel()
        add(model)
        model.cancelEditing()
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.keyText, "")
        XCTAssertEqual(store.load(), SpeechServerSettings())
    }

    // MARK: Edit

    func testEditingKeepsTheSavedTokenWhenTheFieldIsEmpty() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", name: "Old", host: "100.64.0.7", key: key)]))
        let model = makeModel()
        model.startEditing("a")
        XCTAssertEqual(model.nameText, "Old")
        XCTAssertEqual(model.hostText, "100.64.0.7")
        XCTAssertEqual(model.keyText, "", "the saved token is never read back into the field")
        XCTAssertTrue(model.editingHasSavedKey)
        model.nameText = "New"
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertNil(model.formError)
        settle(model)
        XCTAssertEqual(store.load().servers.map(\.name), ["New"])
        XCTAssertEqual(store.load().servers.map(\.id), ["a"], "an edit is the same server")
        XCTAssertEqual(madeKeys, [key])
    }

    func testANewAddressForgetsTheOldReportedNameAndAPastedTokenReplacesTheOld() throws {
        var server = try saved("a", host: "100.64.0.7", key: key)
        server.reportedName = "studio"
        try store.save(SpeechServerSettings(location: .servers, servers: [server]))
        fallback.healthAnswer = .success(Self.fullHealth)
        let model = makeModel()
        model.startEditing("a")
        model.hostText = "100.64.0.8"
        model.keyText = otherKey
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertNil(store.load().servers.first?.reportedName, "another address may be another machine")
        XCTAssertEqual(keys.savedKey(of: "a", in: store), otherKey)
        XCTAssertEqual(keys.keys.count, 1, "the old item is deleted after the switch")
        settle(model)
        XCTAssertEqual(madeKeys, [otherKey])
    }

    // MARK: Order, remove, forget token

    func testMovingAServerChangesWhichIsAskedFirst() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: ["a", "b", "c"].map {
            SpeechServer(id: $0, host: "100.64.0.1")
        }))
        let model = makeModel()
        model.move("c", by: -1)
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.rows.map(\.id), ["a", "c", "b"])
        XCTAssertEqual(store.load().servers.map(\.id), ["a", "c", "b"])
        model.move("a", by: 1)
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().servers.map(\.id), ["c", "a", "b"])
    }

    func testRemovingAServerRemovesItsTokenAndCountsButNotTheOthers() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [
            try saved("a", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2", key: otherKey),
        ]))
        let model = makeModel()
        model.remove("a")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().servers.map(\.id), ["b"])
        XCTAssertEqual(keys.keys, ["b": otherKey])
        XCTAssertEqual(forgotten, ["a"])
        XCTAssertEqual(model.rows.map(\.id), ["b"])
        XCTAssertEqual(store.load().location, .servers, "the choice is left alone")
    }

    /// Switch, then delete-old: a token the Keychain won't delete doesn't
    /// keep the server listed; nothing uses it any more and the next change
    /// deletes it.
    func testAServerIsRemovedEvenWhenItsTokenCannotBeDeletedYet() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [
            try saved("a", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2", key: otherKey),
        ]))
        let model = makeModel()
        keys.deleteFailure = .keychain(status: -25308)
        model.remove("a")
        XCTAssertTrue(model.waitForSaves())
        keys.deleteFailure = nil
        XCTAssertNil(model.formError)
        XCTAssertEqual(store.load().servers.map(\.id), ["b"])
        XCTAssertEqual(forgotten, ["a"])
        XCTAssertEqual(keys.keys["a"], key, "left behind, used by nothing")
        model.rename("b", to: "Office")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(keys.keys, ["b": otherKey], "the next change deletes it")
    }

    func testAServerIsNotRemovedWhenTheListCantBeSaved() throws {
        let (refusing, refusingSuite) = ThrowawayDefaults.make("SpeechServersModelTests.refusing") {
            RefusingDefaults(suite: $0, storage: .memory)
        }
        defer { assertNothingReachedThePlatform(refusing); ThrowawayDefaults.remove(refusingSuite) }
        let store = SpeechServerSettingsStore(defaults: refusing)
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        let model = SpeechServersModel(store: store, keyStore: keys, makeService: { [unowned self] _, _ in fallback },
                                       forgetCounts: { [unowned self] in forgotten.append($0) })
        refusing.refuseList = true
        model.remove("a")
        XCTAssertTrue(model.waitForSaves())
        refusing.refuseList = false
        XCTAssertEqual(store.load().servers.map(\.id), ["a"])
        XCTAssertEqual(keys.keys, ["a": key], "the switch never happened: the token stays")
        XCTAssertTrue(forgotten.isEmpty)
        XCTAssertEqual(model.notice, "Couldn't remove 100.64.0.1. Nothing was changed.")
        XCTAssertEqual(model.rows.map(\.id), ["a"])
    }

    func testForgettingTheTokenKeepsTheServerListed() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        let model = makeModel()
        model.forgetKey("a")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertFalse(keys.hasKey(server: "a"))
        XCTAssertEqual(model.row("a")?.hasKey, false)
        XCTAssertEqual(model.row("a")?.light, .notSetUp)
        XCTAssertEqual(store.load().servers.map(\.host), ["100.64.0.1"])
    }

    func testNoTokenIsEverSavedInPreferences() throws {
        let model = makeModel()
        add(model)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        settle(model)
        for (name, value) in defaults.dictionaryRepresentation() {
            let text = (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            XCTAssertFalse(text.contains("fakeSecret"), name)
        }
        XCTAssertEqual(keys.keys.values.map { $0 }, [key])
    }

    // MARK: No hang, no stale light

    func testConnectNeverBlocksWhileTheServerIsSlow() {
        fallback.holdHealth()
        let model = makeModel()
        add(model)
        let started = Date()
        model.connect()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "the save and the probe run off the calling thread")
        XCTAssertTrue(model.waitForSaves())
        let id = model.rows[0].id
        XCTAssertEqual(model.row(id)?.light, .checking)

        let deadline = Date().addingTimeInterval(2)
        while fallback.calls.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(fallback.calls, ["health"], "the probe is waiting on the slow server")
        model.recheck(id)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(fallback.calls, ["health"], "Check does nothing while a check runs")
        madeLock.lock(); let count = made.count; madeLock.unlock()
        XCTAssertEqual(count, 1)
        fallback.release()
        settle(model)
    }

    /// The production queue: no `work:` is injected (PR #85 review pass 1,
    /// finding 4). A server held at its health check must not keep a healthy
    /// server behind it at Checking.
    func testOneSlowServerDoesNotHoldBackTheOthersLight() throws {
        let slow = ScriptedServerService()
        slow.holdHealth()
        services["100.64.0.1"] = slow
        services["100.64.0.2"] = ScriptedServerService()
        try store.save(SpeechServerSettings(location: .servers, servers: [
            try saved("a", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2", key: otherKey),
        ]))
        let model = SpeechServersModel(store: store, keyStore: keys, makeService: { [unowned self] endpoint, _ in
            services[endpoint.host]!
        })
        model.open()
        let deadline = Date().addingTimeInterval(3)
        while model.row("b")?.light == .checking, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(model.row("b")?.light, Self.ready)
        XCTAssertEqual(model.row("a")?.light, .checking)
        slow.release()
        settle(model)
    }

    /// A new Connect does not wait behind an older probe still stuck on a slow
    /// server, with the production queue.
    func testConnectingAnotherServerDoesNotWaitBehindASlowProbe() throws {
        let slow = ScriptedServerService()
        slow.holdHealth()
        services["100.64.0.1"] = slow
        services["100.64.0.2"] = ScriptedServerService()
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        let model = SpeechServersModel(store: store, keyStore: keys, makeService: { [unowned self] endpoint, _ in
            services[endpoint.host]!
        })
        model.open()
        XCTAssertEqual(model.row("a")?.light, .checking)
        add(model, host: "100.64.0.2", key: otherKey)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        let newID = try XCTUnwrap(model.rows.first { $0.id != "a" }?.id)
        let deadline = Date().addingTimeInterval(3)
        while model.row(newID)?.light == .checking, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(model.row(newID)?.light, Self.ready, "the new server's light does not wait for the slow one")
        XCTAssertEqual(model.row("a")?.light, .checking)
        slow.release()
        settle(model)
    }

    /// A forgotten token changes no saved value; the speech line is told so it
    /// stops trusting a check made with it.
    func testForgettingATokenAnnouncesTheChange() throws {
        let center = NotificationCenter()
        let store = SpeechServerSettingsStore(defaults: defaults, notifications: center)
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        let model = SpeechServersModel(store: store, keyStore: keys)
        var announced = 0
        let observer = center.addObserver(forName: .speechServersChanged, object: nil, queue: nil) { _ in announced += 1 }
        defer { center.removeObserver(observer) }
        model.forgetKey("a")
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(announced, 1)
        XCTAssertFalse(keys.hasKey(server: "a"))
    }

    func testALateAnswerAfterSwitchingToThisMacIsDropped() {
        fallback.holdHealth()
        let model = makeModel()
        add(model)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        let id = model.rows[0].id
        XCTAssertEqual(model.row(id)?.light, .checking)
        model.setLocation(.thisMac)
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.row(id)?.light, .notChecked)
        fallback.release()
        drain(1)
        XCTAssertEqual(model.row(id)?.light, .notChecked, "the old probe's Ready never shows")
    }

    func testALateAnswerForARemovedServerIsDropped() {
        fallback.holdHealth()
        let model = makeModel()
        add(model)
        model.connect()
        XCTAssertTrue(model.waitForSaves())
        let id = model.rows[0].id
        model.remove(id)
        XCTAssertTrue(model.waitForSaves())
        fallback.release()
        drain(0.5)
        XCTAssertEqual(model.rows, [])
        XCTAssertEqual(store.load().servers, [], "a late reported name does not bring it back")
    }

    // MARK: A key change drops the old key's light and check (#106)

    /// Server `a` with `key`, whose check answers with the service `forKey`
    /// gives for the key it was made with; the pane is open and the servers
    /// are selected.
    private func keyedModel(_ forKey: @escaping (String) -> ScriptedServerService) throws -> SpeechServersModel {
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        return SpeechServersModel(store: store, keyStore: keys, makeService: { _, used in forKey(used) })
    }

    /// `voice-hub servers pair-again a --key-file` (the CLI's key change),
    /// off the main thread, while the pane is open.
    private func replaceKeyByCommand(with newKey: String, file: StaticString = #filePath, line: UInt = #line) {
        let owner = SpeechServerWriter.owner(of: store)
        let keyStore: MemoryServerKeyStore = keys
        let result = offMain { owner.perform(keys: keyStore) { SpeechServerEdits().replaceKey("a", with: newKey, in: $0) } }
        guard case .saved = result else { return XCTFail("\(result)", file: file, line: line) }
        drain()
    }

    /// Waits (off the main queue's turn) until `service` was asked `calls`.
    private func waitForCalls(_ service: ScriptedServerService, _ calls: [String],
                              file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while service.calls != calls, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(service.calls, calls, file: file, line: line)
    }

    /// The old key's check is held at `/health`, the key is replaced, then
    /// the old check is let go: its answer never shows on the row of the new
    /// key, and a check with the new key shows its own.
    func testAKeyChangeDropsTheLightAndTheCheckOfTheReplacedKey() throws {
        let oldKey = key, newKey = otherKey
        let old = ScriptedServerService(), new = ScriptedServerService()
        old.voicesAnswer = .failure(.unauthorized(reason: "revoked_key")) // what the old key's check would show
        old.holdHealth()
        let model = try keyedModel { $0 == oldKey ? old : new }
        model.open()
        waitForCalls(old, ["health"])
        XCTAssertEqual(model.row("a")?.light, .checking)

        replaceKeyByCommand(with: newKey)
        let row = try XCTUnwrap(model.row("a"))
        XCTAssertNotEqual(row.server.keyAccount, "a", "the new key is a new item")
        XCTAssertTrue(row.hasKey)
        XCTAssertEqual(row.light, .notChecked, "the old key's Checking does not stay on the new key")

        old.release()
        waitForCalls(old, ["health", "voices"])
        drain()
        XCTAssertEqual(model.row("a")?.light, .notChecked, "the old key's answer is dropped")

        model.recheck("a")
        settle(model)
        XCTAssertEqual(model.row("a")?.light, Self.ready, "a check with the new key shows its answer")
        XCTAssertEqual(new.calls, ["health", "voices", "stt-access"])
    }

    /// The same, with the new key's check answering first: the old key's
    /// late answer never overwrites the new key's light.
    func testALateAnswerOfTheReplacedKeyNeverOverwritesTheNewKeysLight() throws {
        let oldKey = key, newKey = otherKey
        let old = ScriptedServerService(), new = ScriptedServerService()
        old.voicesAnswer = .failure(.unauthorized(reason: "revoked_key"))
        old.holdHealth()
        let model = try keyedModel { $0 == oldKey ? old : new }
        model.open()
        waitForCalls(old, ["health"])
        replaceKeyByCommand(with: newKey)
        model.recheck("a")
        settle(model)
        XCTAssertEqual(model.row("a")?.light, Self.ready)

        old.release()
        waitForCalls(old, ["health", "voices"])
        drain()
        XCTAssertEqual(model.row("a")?.light, Self.ready, "the replaced key's Bad key never shows")
    }

    /// Control: a reload with the same key (a rename by the command) keeps
    /// the light, and a check still running publishes as before: no flicker.
    func testAReloadWithTheSameKeyKeepsTheLightAndTheCheck() throws {
        let service = ScriptedServerService()
        service.holdHealth()
        let model = try keyedModel { _ in service }
        model.open()
        waitForCalls(service, ["health"])
        let owner = SpeechServerWriter.owner(of: store)
        let keyStore: MemoryServerKeyStore = keys
        _ = offMain { owner.perform(keys: keyStore) { SpeechServerEdits().rename("a", to: "Kitchen", in: $0) } }
        drain()
        XCTAssertEqual(model.row("a")?.server.name, "Kitchen", "the pane reloaded")
        XCTAssertEqual(model.row("a")?.server.keyAccount, "a", "the same key")
        XCTAssertEqual(model.row("a")?.light, .checking, "the running check stays")
        service.release()
        settle(model)
        XCTAssertEqual(model.row("a")?.light, Self.ready, "and publishes")

        _ = offMain { owner.perform(keys: keyStore) { SpeechServerEdits().rename("a", to: "Office", in: $0) } }
        drain()
        XCTAssertEqual(model.row("a")?.server.name, "Office")
        XCTAssertEqual(model.row("a")?.light, Self.ready, "a shown light stays")
        XCTAssertEqual(service.calls, ["health", "voices", "stt-access"], "no new check")
    }

    // MARK: Opening Settings

    func testOpeningSettingsChecksEverySetUpServerOnce() throws {
        services["100.64.0.1"] = ScriptedServerService()
        services["100.64.0.2"] = ScriptedServerService()
        try store.save(SpeechServerSettings(location: .servers, servers: [
            try saved("a", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2", key: otherKey),
            try saved("c", host: "100.64.0.3"),
        ]))
        let model = makeModel()
        XCTAssertEqual(model.rows.map(\.light), [.notChecked, .notChecked, .notSetUp])
        model.open()
        settle(model)
        XCTAssertEqual(services["100.64.0.1"]?.calls, ["health", "voices", "stt-access"])
        XCTAssertEqual(services["100.64.0.2"]?.calls, ["health", "voices", "stt-access"])
        XCTAssertTrue(fallback.calls.isEmpty, "no token, no request")
    }

    func testOpeningSettingsDoesNotCheckWhenThisMacIsChosen() throws {
        try store.save(SpeechServerSettings(location: .thisMac, servers: [try saved("a", host: "100.64.0.7", key: key)]))
        let model = makeModel()
        model.open()
        XCTAssertEqual(model.row("a")?.light, .notChecked)
        XCTAssertTrue(fallback.calls.isEmpty)
    }

    // MARK: Changes from voice-hub servers (#103)

    /// The command changes the same saved list off the main thread: the open
    /// pane shows it, without asking any server.
    func testTheOpenPaneShowsWhatTheCommandChanged() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [
            try saved("a", name: "Studio", host: "100.64.0.1", key: key), try saved("b", host: "100.64.0.2", key: otherKey),
        ]))
        let model = makeModel()
        let edits = SpeechServerEdits()
        let owner = SpeechServerWriter.owner(of: store)
        let keyStore: MemoryServerKeyStore = self.keys
        offMain {
            owner.perform(keys: keyStore) { tx in
                _ = edits.rename("a", to: "Kitchen", in: tx)
                _ = edits.move("b", by: -1, in: tx)
                _ = edits.forgetKey("a", in: tx)
            }
        }
        drain()
        XCTAssertEqual(model.rows.map(\.id), ["b", "a"])
        XCTAssertEqual(model.row("a")?.server.name, "Kitchen")
        XCTAssertEqual(model.row("a")?.hasKey, false)
        XCTAssertEqual(model.row("a")?.light, .notSetUp)
        XCTAssertTrue(fallback.calls.isEmpty, "nothing was asked")
    }

    /// A server removed by the command closes its open Edit form, so Connect
    /// can't bring it back or save a new server in its place.
    func testAFormForAServerTheCommandRemovedCloses() throws {
        try store.save(SpeechServerSettings(location: .servers, servers: [try saved("a", host: "100.64.0.1", key: key)]))
        let model = makeModel()
        model.startEditing("a")
        model.keyText = otherKey
        XCTAssertTrue(model.isEditing)
        let owner = SpeechServerWriter.owner(of: store)
        let keyStore: MemoryServerKeyStore = self.keys
        offMain { _ = owner.perform(keys: keyStore) { SpeechServerEdits().remove("a", in: $0) } }
        drain()
        XCTAssertFalse(model.isEditing)
        XCTAssertNil(model.editingID)
        XCTAssertEqual(model.keyText, "", "the typed key is gone with the form")
        XCTAssertEqual(model.rows, [])
        XCTAssertEqual(store.load().servers, [])
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testTheModelNeverPrintsTheToken() {
        let model = makeModel()
        add(model)
        var dumped = ""
        dump(model, to: &dumped)
        for text in [model.description, "\(model)", String(reflecting: model), dumped] {
            XCTAssertFalse(text.contains("fakeSecret"), text)
        }
    }
}

/// A server service whose answers the test sets; `holdHealth` makes `health`
/// wait until `release`, standing in for a slow server.
final class ScriptedServerService: SpeechServerService {
    var healthAnswer: Result<ServerHealth, SpeechServerError> = .success(ServerHealth(status: "ok", version: nil, whisper: true,
                                                                     kokoro: true, piper: false))
    var sttAccessAnswer: Result<Void, SpeechServerError> = .success(())
    var voicesAnswer: Result<ServerVoiceList, SpeechServerError> = .success(ServerVoiceList(engine: "kokoro", defaultVoice: "River",
                                                                           voices: []))
    private let lock = NSLock()
    private var recorded: [String] = []
    private var gate: DispatchSemaphore?

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func holdHealth() {
        lock.lock(); gate = DispatchSemaphore(value: 0); lock.unlock()
    }

    func release() {
        lock.lock(); let held = gate; gate = nil; lock.unlock()
        held?.signal()
    }

    private func record(_ call: String) {
        lock.lock(); recorded.append(call); lock.unlock()
    }

    func health() throws -> ServerHealth {
        record("health")
        lock.lock(); let held = gate; lock.unlock()
        _ = held?.wait(timeout: .now() + 5)
        return try healthAnswer.get()
    }

    func voices(engine: String?) throws -> ServerVoiceList {
        record("voices")
        return try voicesAnswer.get()
    }

    func transcribe(audioFile: URL, model: String?, language: String?,
                    budget: TimeInterval, isCancelled: (() -> Bool)?) throws -> ServerTranscript {
        record("transcribe")
        throw SpeechServerError.unreachable
    }

    func synthesize(_ request: ServerSpeechRequest, budget: TimeInterval,
                    isCancelled: (() -> Bool)?) throws -> ServerSynthesizedAudio {
        record("synthesize")
        throw SpeechServerError.unreachable
    }

    func job(id: String) throws -> ServerJob {
        record("job")
        throw SpeechServerError.unreachable
    }

    func checkTranscriptionAccess() throws {
        record("stt-access")
        try sttAccessAnswer.get()
    }
}

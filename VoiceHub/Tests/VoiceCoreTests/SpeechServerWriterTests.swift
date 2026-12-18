import XCTest
@testable import VoiceCore

/// A key store whose next calls can be held or turned into refusals, for
/// the writer's schedules. Never the user's Keychain.
private final class ScheduledKeyStore: ServerKeyStore {
    let inner: MemoryServerKeyStore
    private let lock = NSLock()
    /// Runs once, at the start of the next `saveKey` (with the item's name).
    var onSave: ((String) -> Void)?
    /// Items whose `loadKey` the Keychain refuses.
    var unreadable: Set<String> = []
    /// Items whose `deleteKey` the Keychain refuses.
    var undeletable: Set<String> = []

    init(_ inner: MemoryServerKeyStore) { self.inner = inner }

    func loadKey(server: String) throws -> String? {
        if unreadable.contains(server) { throw ServerKeyStoreError.keychain(status: -25308) }
        return try inner.loadKey(server: server)
    }

    func saveKey(_ key: String, server: String) throws {
        lock.lock(); let hook = onSave; onSave = nil; lock.unlock()
        hook?(server)
        try inner.saveKey(key, server: server)
    }

    func deleteKey(server: String) throws {
        if undeletable.contains(server) { throw ServerKeyStoreError.keychain(status: -25244) }
        try inner.deleteKey(server: server)
    }

    func hasKey(server: String) -> Bool { inner.hasKey(server: server) }
}

/// #103 redesign: the one owner of the speech-server list and its keys.
/// One serial queue, write-new / switch / delete-old, no undo.
final class SpeechServerWriterTests: XCTestCase {
    private var suiteName = ""
    private var defaults: TestDefaults!
    private var memory: MemoryServerKeyStore!
    private var keys: ScheduledKeyStore!
    private var store: SpeechServerSettingsStore!
    private var owner: SpeechServerWriter!
    private var logged: [String] = []
    private let edits = SpeechServerEdits()

    private let oldKey = "vhk_aaaaaaaa_theOldKey0123456789"
    private let keyA = "vhk_bbbbbbbb_cancelledWriterKey01"
    private let keyB = "vhk_cccccccc_secondWriterKey0123"

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServerWriterTests") { TestDefaults(suite: $0, storage: .memory) }
        suiteName = throwaway.suite
        defaults = throwaway.defaults
        memory = MemoryServerKeyStore(keys: ["a": oldKey])
        keys = ScheduledKeyStore(memory)
        store = SpeechServerSettingsStore(defaults: defaults, notifications: NotificationCenter())
        XCTAssertNoThrow(try store.save(SpeechServerSettings(location: .servers, servers: [
            SpeechServer(id: "a", name: "Studio", host: "100.64.0.1"),
            SpeechServer(id: "b", name: "Office", host: "100.64.0.2"),
        ])))
        owner = SpeechServerWriter.owner(of: store)
        logged = []
        owner.log = { [unowned self] line in
            lock.lock(); logged.append(line); lock.unlock()
        }
    }

    private let lock = NSLock()

    override func tearDown() {
        owner.log = { _ in }
        owner = nil
        store = nil
        assertNothingReachedThePlatform(defaults)
        defaults = nil
        ThrowawayDefaults.remove(suiteName)
        super.tearDown()
    }

    private var listBytes: Data? { defaults.data(forKey: SpeechServerSettingsStore.serversKey) }
    private var recorded: Data? { defaults.data(forKey: SpeechServerWriter.itemsToCheckKey) }

    private func form(_ key: String) -> ServerForm {
        ServerForm(name: "Studio", host: "100.64.0.1", port: "8788", key: key)
    }

    /// Runs `work` on a background thread; the handle waits for it with
    /// the main queue running, so nothing here can hang the test run.
    private func background(_ work: @escaping () -> Void) -> () -> Bool {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { work(); done.signal() }
        return {
            let deadline = Date().addingTimeInterval(10)
            while done.wait(timeout: .now()) == .timedOut {
                if Date() > deadline { return false }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }
            return true
        }
    }

    // MARK: The reviewer's mixed schedules (cancel A, B succeeds)

    /// A (a Pair again whose caller goes away) is cancelled while its new
    /// key is in the Keychain; B (`servers pair-again --key-file`) arrives
    /// meanwhile. B waits for A; A's cleanup deletes only its own new item;
    /// B's key is the one saved and nothing of A is left.
    func testACancelledWriterNeverTouchesTheKeyTheNextWriterSaves() throws {
        var cancelled = false
        var finishB: (() -> Bool)?
        var bResult: SpeechServerEdits.KeySave?
        keys.onSave = { [unowned self] item in
            // A's new item is being written: B arrives now, from another thread.
            XCTAssertEqual(item.hasPrefix("a."), true)
            finishB = background { [unowned self] in
                bResult = owner.perform(keys: keys) { edits.replaceKey("a", with: keyB, in: $0) }
            }
            cancelled = true
        }
        let aResult = offMain { owner.perform(keys: keys) { [unowned self] in
            edits.save(form(keyA), editing: store.load().server(id: "a"), hasSavedKey: true,
                       isCancelled: { cancelled }, in: $0)
        } }
        XCTAssertEqual(aResult, .cancelled)
        XCTAssertEqual(try XCTUnwrap(finishB)(), true, "B finished")
        guard case .saved = bResult else { return XCTFail("B was not saved: \(String(describing: bResult))") }
        XCTAssertEqual(memory.savedKey(of: "a", in: store), keyB)
        XCTAssertEqual(memory.items(of: "a").count, 1, "only B's item is left: A's is gone, the old one retired")
        XCTAssertFalse(memory.keys.values.contains(keyA))
        XCTAssertFalse(memory.keys.values.contains(oldKey))
        XCTAssertNil(recorded, "nothing left to check")
    }

    /// Same schedule, and the Keychain also refuses to delete A's new item:
    /// it stays recorded, B still succeeds, and the next operation deletes
    /// A's item and never B's.
    func testACancelledWritersLeftoverIsDeletedLaterAndNeverTheNextWritersKey() throws {
        var cancelled = false
        var aItem = ""
        keys.onSave = { [unowned self] item in
            aItem = item
            keys.undeletable = [item]
            cancelled = true
        }
        let aResult = offMain { owner.perform(keys: keys) { [unowned self] in
            edits.replaceKey("a", with: keyA, isCancelled: { cancelled }, in: $0)
        } }
        XCTAssertEqual(aResult, .cancelled)
        XCTAssertEqual(memory.keys[aItem], keyA, "the Keychain kept A's item")
        XCTAssertEqual(memory.savedKey(of: "a", in: store), oldKey, "the list still names the old key")

        keys.undeletable = []
        guard case .saved = offMain({ owner.perform(keys: keys, { [unowned self] in edits.replaceKey("a", with: keyB, in: $0) }) }) else {
            return XCTFail("B was not saved")
        }
        XCTAssertNil(memory.keys[aItem], "A's leftover is deleted by the next operation")
        XCTAssertEqual(memory.savedKey(of: "a", in: store), keyB)
        XCTAssertEqual(memory.items(of: "a").count, 1)
        XCTAssertEqual(logged.filter { $0.contains("deleted a Keychain item") }.count, 1, "one line")
        XCTAssertTrue(logged.allSatisfy { !$0.contains("vhk_") }, "no key is ever logged")
    }

    /// Operations handed over one after another run one at a time, in that order.
    func testOperationsRunOneAtATimeInTheOrderTheyArrive() throws {
        var order: [String] = []
        var running = 0, most = 0
        func step(_ name: String) {
            lock.lock(); running += 1; most = max(most, running); order.append(name); lock.unlock()
            Thread.sleep(forTimeInterval: 0.002)
            lock.lock(); running -= 1; lock.unlock()
        }
        let group = DispatchGroup()
        for index in 0..<24 {
            group.enter()
            owner.enqueue(keys: keys, { _ in step("op\(index)") }, then: { _ in group.leave() })
        }
        let deadline = Date().addingTimeInterval(10)
        while group.wait(timeout: .now()) == .timedOut, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(order, (0..<24).map { "op\($0)" }, "in arrival order")
        XCTAssertEqual(most, 1, "one at a time")
    }

    // MARK: No lock while posting, no deadlock

    /// A background remove and a main-thread edit, with an observer of
    /// `.speechServersChanged` that reads the list and waits for the main
    /// queue synchronously when it is not on it (as an observer may). Both
    /// finish; the observer always runs on the main queue, never inside an
    /// operation. Timeout-guarded.
    func testABackgroundRemoveAndAMainThreadEditWithASynchronousMainObserverFinish() throws {
        let center = NotificationCenter()
        let (observedDefaults, suite) = ThrowawayDefaults.make("SpeechServerWriterTests.observed") { TestDefaults(suite: $0, storage: .memory) }
        defer { assertNothingReachedThePlatform(observedDefaults); ThrowawayDefaults.remove(suite) }
        let observedStore = SpeechServerSettingsStore(defaults: observedDefaults, notifications: center)
        try observedStore.save(SpeechServerSettings(location: .servers, servers: (0..<8).map {
            SpeechServer(id: "s\($0)", host: "100.64.0.\($0 + 1)")
        }))
        let observedOwner = SpeechServerWriter.owner(of: observedStore)
        var calls = 0, postedOffMain = 0, inside = 0
        let observer = center.addObserver(forName: .speechServersChanged, object: nil, queue: nil) { _ in
            if !Thread.isMainThread { postedOffMain += 1; DispatchQueue.main.sync {} }
            if observedOwner.isCurrent { inside += 1 }
            _ = observedStore.load()
            calls += 1
        }
        defer { center.removeObserver(observer) }
        let model = SpeechServersModel(store: observedStore, keyStore: memory)
        let finished = background {
            for index in 0..<4 {
                _ = observedOwner.perform(keys: self.memory) { SpeechServerEdits().remove("s\(index)", in: $0) }
            }
        }
        for index in 4..<8 { model.rename("s\(index)", to: "Box \(index)") }
        XCTAssertTrue(model.waitForSaves(timeout: 10), "the pane's edits answered")
        XCTAssertTrue(finished(), "the background removes finished")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStore.load().servers.map(\.id), ["s4", "s5", "s6", "s7"])
        XCTAssertEqual(observedStore.load().servers.map(\.name), ["Box 4", "Box 5", "Box 6", "Box 7"])
        XCTAssertGreaterThan(calls, 0)
        XCTAssertEqual(postedOffMain, 0, "posted on the main queue")
        XCTAssertEqual(inside, 0, "never inside an operation")
    }

    /// The main thread never waits for the owner: the pane's edit returns
    /// while an operation still runs.
    func testThePaneNeverWaitsForAnOperation() throws {
        let model = SpeechServersModel(store: store, keyStore: keys)
        let release = DispatchSemaphore(value: 0)
        owner.enqueue(keys: nil, { _ in _ = release.wait(timeout: .now() + 5) })
        let started = Date()
        model.rename("b", to: "Kitchen")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertTrue(model.isSaving)
        release.signal()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(store.load().server(id: "b")?.name, "Kitchen")
    }

    // MARK: Unreadable aborts before any write

    func testAnUnreadableKeyAbortsBeforeAnyWrite() throws {
        keys.unreadable = ["a"]
        let before = listBytes
        XCTAssertEqual(offMain { owner.perform(keys: keys) { [unowned self] in edits.replaceKey("a", with: keyB, in: $0) } }, .keyUnreadable)
        XCTAssertEqual(offMain { owner.perform(keys: keys) { [unowned self] in
            edits.save(form(keyB), editing: store.load().server(id: "a"), hasSavedKey: true, in: $0)
        } }, .keyUnreadable)
        XCTAssertEqual(listBytes, before, "the list is as it was")
        XCTAssertEqual(memory.keys, ["a": oldKey], "no item was written or deleted")
        XCTAssertNil(recorded, "nothing was recorded either")
    }

    func testAnUnreadableListAbortsBeforeAnyWrite() throws {
        defaults.set(Data("{\"not\":\"a list\"}".utf8), forKey: SpeechServerSettingsStore.serversKey)
        let before = listBytes
        XCTAssertEqual(offMain { owner.perform(keys: keys) { [unowned self] in edits.replaceKey("a", with: keyB, in: $0) } }, .listNotSaved)
        XCTAssertEqual(offMain { owner.perform(keys: keys) { [unowned self] in edits.save(form(keyB), editing: nil, hasSavedKey: false, in: $0) } },
                       .listNotSaved)
        XCTAssertEqual(offMain { owner.perform(keys: keys) { [unowned self] in edits.remove("a", in: $0) } }, .notSaved)
        XCTAssertEqual(listBytes, before)
        XCTAssertEqual(memory.keys, ["a": oldKey])
    }

    // MARK: Leftovers

    /// What a crash between the new item and the switch leaves: a recorded
    /// item the list does not name. The next operation deletes it (one
    /// line) and keeps every item the list names.
    func testAnItemLeftByACrashIsDeletedByTheNextOperation() throws {
        memory = MemoryServerKeyStore(keys: ["a": oldKey, "a.0123456789abcdef": keyA, "b": keyB])
        keys = ScheduledKeyStore(memory)
        defaults.set(try JSONEncoder().encode(["a", "a.0123456789abcdef"]), forKey: SpeechServerWriter.itemsToCheckKey)
        _ = offMain { owner.perform(keys: keys) { [unowned self] in edits.rename("b", to: "Kitchen", in: $0) } }
        XCTAssertEqual(memory.keys, ["a": oldKey, "b": keyB], "the leftover is gone; what the list names stays")
        XCTAssertNil(recorded)
        XCTAssertEqual(logged.count, 1)
    }

    /// A record this build did not write is never acted on.
    func testARecordThisBuildDidNotWriteDeletesNothing() throws {
        memory = MemoryServerKeyStore(keys: ["a": oldKey, "c": keyA])
        keys = ScheduledKeyStore(memory)
        defaults.set(Data("[\"c\", \"../x\"]".utf8), forKey: SpeechServerWriter.itemsToCheckKey)
        _ = offMain { owner.perform(keys: keys) { [unowned self] in edits.rename("b", to: "Kitchen", in: $0) } }
        XCTAssertEqual(memory.keys, ["a": oldKey, "c": keyA])
        XCTAssertTrue(logged.isEmpty)
    }

    /// Nothing recorded is deleted while the list can't be read.
    func testNothingIsDeletedWhileTheListCantBeRead() throws {
        memory = MemoryServerKeyStore(keys: ["a": oldKey, "c": keyA])
        keys = ScheduledKeyStore(memory)
        defaults.set(try JSONEncoder().encode(["a", "c"]), forKey: SpeechServerWriter.itemsToCheckKey)
        defaults.set(Data("{}".utf8), forKey: SpeechServerSettingsStore.serversKey)
        _ = offMain { owner.perform(keys: keys) { [unowned self] in edits.rename("b", to: "Kitchen", in: $0) } }
        XCTAssertEqual(memory.keys, ["a": oldKey, "c": keyA])
    }

    /// Write-new, switch, delete-old, in that order: the old item is
    /// deleted only after the list names the new one.
    func testANewKeyIsWrittenThenSwitchedToThenTheOldOneDeleted() throws {
        owner.makeKeyItem = { "00000000000000aa" }
        defer { owner.makeKeyItem = SpeechServer.newKeyItem }
        var listAtDelete: SpeechServerSettings?
        final class Watch: ServerKeyStore {
            let inner: ServerKeyStore
            let onDelete: (String) -> Void
            init(_ inner: ServerKeyStore, _ onDelete: @escaping (String) -> Void) { self.inner = inner; self.onDelete = onDelete }
            func loadKey(server: String) throws -> String? { try inner.loadKey(server: server) }
            func saveKey(_ key: String, server: String) throws { try inner.saveKey(key, server: server) }
            func deleteKey(server: String) throws { onDelete(server); try inner.deleteKey(server: server) }
            func hasKey(server: String) -> Bool { inner.hasKey(server: server) }
        }
        let watched = Watch(keys) { [unowned self] item in
            if item == "a" { listAtDelete = SpeechServerSettingsStore(defaults: defaults).load() }
        }
        guard case .saved = offMain({ owner.perform(keys: watched, { [unowned self] in edits.replaceKey("a", with: keyB, in: $0) }) }) else {
            return XCTFail("not saved")
        }
        XCTAssertEqual(listAtDelete?.server(id: "a")?.keyItem, "00000000000000aa", "the list was switched before the delete")
        XCTAssertEqual(memory.keys, ["a.00000000000000aa": keyB])
        XCTAssertEqual(store.load().server(id: "a")?.keyAccount, "a.00000000000000aa")
    }

    // MARK: One writer

    /// Every write of the list or a server key goes through the owner. A
    /// second writer (a store `save`/`commit`, a `saveKey`/`deleteKey`, a
    /// Reset or the key move outside an operation) fails this test.
    func testEveryWriteOfTheListOrAKeyGoesThroughTheOneOwner() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        // The owner itself, the store and key store that it calls (their own
        // definitions), and nothing else.
        let owners: Set<String> = ["SpeechServerWriter.swift", "SpeechServerSettings.swift", "ServerKeyStore.swift"]
        let writes = [".saveKey(", ".deleteKey(", "serverStore.save(", "SpeechServerSettingsStore().save(",
                      "store.save(", "store.commit(", ".commit(", "store.resetUnreadableList(", ".moveLegacyKey(",
                      "saveSpeechServerSettings("]
        var found: [String] = []
        let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        XCTAssertTrue(files.contains("SpeechServerWriter.swift"))
        for file in files where !owners.contains((file as NSString).lastPathComponent) {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                for write in writes where code.contains(write) {
                    found.append("\(file):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        // What may remain: calls on the owner's Transaction (`tx.`/`$0.`),
        // which only exist inside an operation.
        let outside = found.filter { line in
            !(line.contains("tx.deleteKey(") || line.contains("$0.moveLegacyKey(") || line.contains("$0.resetUnreadableList("))
        }
        XCTAssertEqual(outside, [], "a write outside the owner")

        // The writers name the owner.
        for file in ["SpeechServerCommands.swift", "SpeechServerPairing.swift", "SpeechServerConnect.swift",
                     "SpeechServersModel.swift", "SpeechServerPaths.swift", "VoiceAppState.swift", "SettingsRegistry.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("SpeechServerWriter.owner(of:"), "\(file) does not go through the owner")
        }
    }

    // MARK: The main thread never waits for the owner (review pass 4, finding 1)

    private func source(_ name: String) throws -> String {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        return try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
    }

    /// The text of the block whose `{` is the first one at or after `start`.
    private func block(in text: String, from start: String.Index) -> Substring? {
        guard let open = text[start...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = open
        while index < text.endIndex {
            switch text[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return text[open...index] }
            default: break
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// `perform` waits and so traps on the main queue; the main-thread wait
    /// (a nested run loop while the operation runs) is gone, so an operation
    /// whose preferences write waits for a main-queue observer can never be
    /// waited for by the main thread.
    func testPerformHasNoMainThreadPathAndTrapsOnTheMainQueue() throws {
        let text = try source("SpeechServerWriter.swift")
        XCTAssertFalse(text.contains("MainWait"), "no main-thread wait")
        XCTAssertFalse(text.contains("RunLoop.main.run"), "no nested run loop")
        XCTAssertFalse(text.contains("Thread.isMainThread"), "no main-thread branch")
        let perform = try XCTUnwrap(text.range(of: "func perform<T>("))
        let body = try XCTUnwrap(block(in: text, from: perform.upperBound))
        XCTAssertTrue(body.contains("dispatchPrecondition(condition: .notOnQueue(.main))"), String(body))
        XCTAssertTrue(body.contains("queue.sync"), String(body))
    }

    /// No code that runs on the main thread reaches `perform`: the pane and
    /// the registry's main-thread setter enqueue; every `perform` caller says
    /// where it runs (`// Off main:`); no control handler's `call.onMain`
    /// block waits for the owner; `settings set speech.engine` picks its
    /// background route from the registry's own key, in any spelling.
    func testNoMainThreadCodeWaitsForTheOwner() throws {
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoiceCore")
        let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        var callers: Set<String> = []
        for file in files where (file as NSString).lastPathComponent != "SpeechServerWriter.swift" {
            let lines = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where (line.components(separatedBy: "//").first ?? "").contains(".perform(keys:") {
                callers.insert((file as NSString).lastPathComponent)
                let above = lines[max(0, number - 3)..<number].joined(separator: "\n")
                XCTAssertTrue(above.contains("// Off main:"), "\(file):\(number + 1) waits for the owner without saying it runs off main")
            }
        }
        XCTAssertEqual(callers, ["SpeechServerCommands.swift", "SpeechServerConnect.swift", "SpeechServerPairing.swift",
                                 "SpeechServerPaths.swift", "SettingsRegistry.swift"],
                       "a new caller of perform: say where it runs, or enqueue")

        // App startup also enqueues, retaining the current-format key sweep.
        let appState = try source("VoiceAppState.swift")
        XCTAssertTrue(appState.contains(".enqueue(keys: KeychainServerKeyStore.shared)"))
        XCTAssertFalse(appState.contains(".perform(keys:"))

        // The pane only enqueues.
        let model = try source("SpeechServersModel.swift")
        XCTAssertTrue(model.contains(".enqueue(keys:"))
        XCTAssertFalse(model.contains(".perform(keys:"))
        XCTAssertFalse(model.contains("saveSpeechEngine("))

        // The registry's setter for the live app runs inside `call.onMain`: it enqueues.
        let registry = try source("SettingsRegistry.swift")
        let liveSetter = try XCTUnwrap(registry.range(of: "func saveSpeechServerLocation(_ location: SpeechEngineLocation) throws {"))
        let setter = try XCTUnwrap(block(in: registry, from: liveSetter.lowerBound))
        XCTAssertTrue(setter.contains(".enqueue(keys:"), String(setter))
        XCTAssertFalse(setter.contains(".perform("), String(setter))
        XCTAssertFalse(setter.contains("saveSpeechEngine("), String(setter))
        let waited = try XCTUnwrap(registry.range(of: "static func saveSpeechEngine("))
        XCTAssertTrue(try XCTUnwrap(block(in: registry, from: waited.upperBound))
            .contains("dispatchPrecondition(condition: .notOnQueue(.main))"))

        // No main-queue block of a control handler waits for the owner.
        for file in files where (file as NSString).lastPathComponent.hasPrefix("ControlCommands") {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            var searchFrom = text.startIndex
            while let onMain = text.range(of: "call.onMain {", range: searchFrom..<text.endIndex) {
                let body = try XCTUnwrap(block(in: text, from: onMain.lowerBound))
                for needle in [".perform(keys:", "saveSpeechEngine(", "SpeechServerWriter"] {
                    XCTAssertFalse(body.contains(needle), "\(file): a call.onMain block reaches \(needle)")
                }
                searchFrom = onMain.upperBound
            }
        }

        // `settings set speech.engine`: the route follows the registry's key,
        // and the wait runs on a background queue, never in `call.onMain`.
        let settings = try source("ControlCommands+Settings.swift")
        XCTAssertTrue(settings.contains("SettingsRegistry.speechEngineChange(key: key, value: value)"))
        XCTAssertFalse(settings.contains("key == SettingsRegistry.speechEngineKey"), "never the literal spelling")
        XCTAssertTrue(registry.contains("guard let canonical = definition(key)?.key, canonical == speechEngineKey"))
        let save = try XCTUnwrap(settings.range(of: "SettingsRegistry.saveSpeechEngine("))
        let before = settings[..<save.lowerBound]
        let background = try XCTUnwrap(before.range(of: "DispatchQueue.global(", options: .backwards))
        if let onMain = before.range(of: "call.onMain", options: .backwards) {
            XCTAssertLessThan(onMain.lowerBound, background.lowerBound, "the wait is inside the background block")
        }
        XCTAssertTrue(settings.contains("get(engine.key)"), "the reply reads the registry's key")
    }

    /// One owner per saved list, whatever store value names it.
    func testEveryStoreOfOneListHasTheSameOwner() {
        XCTAssertTrue(SpeechServerWriter.owner(of: SpeechServerSettingsStore(defaults: defaults)) === owner)
        let (other, otherSuite) = ThrowawayDefaults.make("SpeechServerWriterTests.other")
        defer { ThrowawayDefaults.remove(otherSuite) }
        XCTAssertFalse(SpeechServerWriter.owner(of: SpeechServerSettingsStore(defaults: other)) === owner)
    }
}

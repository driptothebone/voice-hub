import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import VoiceCore

extension XCTestCase {
    /// Runs `body` in a killable child test process. A stuck thread in a
    /// broken implementation must never hang or poison the rest of the suite:
    /// the child is killed after `seconds` and the test fails.
    func inPersistenceChild(test: String = #function, seconds: TimeInterval = 5, _ body: () throws -> Void) throws {
        let name = String(test.prefix { $0 != "(" })
        let marker = "VOICEHUB_PERSISTENCE_CHILD"
        if ProcessInfo.processInfo.environment[marker] == name { try body(); return }
        let child = Process()
        let filter = "\(String(reflecting: type(of: self)))/\(name)"
        #if os(macOS)
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", filter, Bundle(for: type(of: self)).bundleURL.path]
        #else
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [filter]
        #endif
        var environment = ProcessInfo.processInfo.environment
        environment[marker] = name
        environment["SDKROOT"] = "macosx"
        child.environment = environment
        try child.run()
        let deadline = Date().addingTimeInterval(seconds)
        while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            return XCTFail("persistence deadlocked (child killed after \(Int(seconds)) seconds): \(name)")
        }
        XCTAssertEqual(child.terminationStatus, 0, "persistence child failed: \(name)")
    }
}

/// Fault injection for current-format list and key operations. Each test
/// runs in a killable child so observers can never hang the suite.
final class SpeechServerPersistenceTests: XCTestCase {
    static let firstKey = "vhk_aaaaaaaa_fixtureKey"
    static let host = "100.101.102.103"
    static let port = 18788

    // MARK: A Mac's saved state across launches

    /// What is on disk: one preferences domain and the Keychain items. It
    /// outlives every launch; a launch's lost writes never reach it.
    final class Disk {
        private let lock = NSLock()
        private var values: [String: Any] = [:]
        private var items: [String: String] = [:]

        /// An already-configured server and its current-format key item.
        static func configured() throws -> Disk {
            let disk = Disk()
            disk.setValue("servers", SpeechServerSettingsStore.locationKey)
            let list = try JSONEncoder().encode([SpeechServer(id: "first", host: host, port: port)])
            disk.setValue(list, SpeechServerSettingsStore.serversKey)
            disk.setItem(firstKey, "server-first")
            return disk
        }

        func value(_ key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return values[key] }
        func setValue(_ value: Any?, _ key: String) { lock.lock(); values[key] = value; lock.unlock() }
        func item(_ name: String) -> String? { lock.lock(); defer { lock.unlock() }; return items[name] }
        func setItem(_ key: String?, _ name: String) { lock.lock(); items[name] = key; lock.unlock() }
        var keys: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(values.keys) }
        var itemNames: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(items.keys) }
    }

    /// One run of the app over a `Disk`. It can be killed (every later write is
    /// lost, as if the process were gone), refuse or damage given writes, or
    /// pause before one. Every attempted write is logged by label.
    final class Launch {
        enum Outcome { case applied, refused, lost }

        let disk: Disk
        private let lock = NSLock()
        private var count = 0
        private var writes: [String] = []
        private var killed = false
        /// The app dies just before this write (0 = before the first one).
        var crashBefore: Int?
        /// Writes with these labels do not take; the app goes on.
        var refuse: Set<String> = []
        /// Only the first write with each of these labels does not take.
        var refuseOnce: Set<String> = []
        /// Writes with these labels store these bytes instead of the value.
        var garble: [String: Data] = [:]
        private var pauseLabel: String?
        let paused = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)

        init(_ disk: Disk) { self.disk = disk }

        var log: [String] { lock.lock(); defer { lock.unlock() }; return writes }
        func pause(before label: String) { lock.lock(); pauseLabel = label; lock.unlock() }
        /// The process is gone: nothing it does from now on reaches the disk.
        func write(_ label: String) -> Outcome {
            lock.lock()
            let index = count
            count += 1
            writes.append(label)
            let pause = pauseLabel == label
            if pause { pauseLabel = nil }
            lock.unlock()
            if pause {
                paused.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
            lock.lock(); defer { lock.unlock() }
            if let crashBefore, index >= crashBefore { killed = true }
            if killed { return .lost }
            if refuseOnce.remove(label) != nil { return .refused }
            return refuse.contains(label) ? .refused : .applied
        }
    }

    /// Preferences on a `Disk`. Like macOS, every write that takes posts
    /// `UserDefaults.didChangeNotification` synchronously.
    final class DiskDefaults: ThrowawayDefaults.Suite {
        let launch: Launch

        /// `suite`: a `ThrowawayDefaults` name; nothing is written to it.
        init?(_ launch: Launch, suite: String) {
            self.launch = launch
            super.init(suiteName: suite)
        }

        override func object(forKey defaultName: String) -> Any? { launch.disk.value(defaultName) }
        override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
        override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
        override func synchronize() -> Bool { true }

        override func set(_ value: Any?, forKey defaultName: String) {
            let label = "set \(defaultName)"
            guard launch.write(label) == .applied else { return }
            launch.disk.setValue(launch.garble[label] ?? value, defaultName)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
        }

        override func removeObject(forKey defaultName: String) {
            guard launch.write("remove \(defaultName)") == .applied else { return }
            launch.disk.setValue(nil, defaultName)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
        }
    }

    static let refusedByKeychain = ServerKeyStoreError.keychain(status: -25308)

    /// The servers' own Keychain items on a `Disk`.
    final class DiskKeys: ServerKeyStore {
        let launch: Launch
        init(_ launch: Launch) { self.launch = launch }

        func loadKey(server: String) throws -> String? { launch.disk.item("server-\(server)") }
        func hasKey(server: String) -> Bool { launch.disk.item("server-\(server)") != nil }

        func saveKey(_ key: String, server: String) throws {
            guard let key = ServerKeyFormat.normalized(key) else { throw ServerKeyStoreError.invalidKey }
            switch launch.write("key save") {
            case .applied: launch.disk.setItem(key, "server-\(server)")
            case .refused: throw SpeechServerPersistenceTests.refusedByKeychain
            case .lost: return
            }
        }

        func deleteKey(server: String) throws {
            switch launch.write("key delete") {
            case .applied: launch.disk.setItem(nil, "server-\(server)")
            case .refused: throw SpeechServerPersistenceTests.refusedByKeychain
            case .lost: return
            }
        }
    }

    struct App {
        let defaults: DiskDefaults
        let store: SpeechServerSettingsStore
        let keys: DiskKeys
    }

    /// A launch with an observer that reads settings again on every change.
    func app(_ launch: Launch) -> App {
        let defaults = diskDefaults(launch)
        let store = SpeechServerSettingsStore(defaults: defaults)
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { _ in
            _ = store.load()
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }
        return App(defaults: defaults, store: store, keys: DiskKeys(launch))
    }

    func readApp(_ launch: Launch) -> (App, SpeechServerSettings) {
        let app = app(launch)
        return (app, app.store.load())
    }

    /// Preferences on `launch`'s disk, under a throwaway suite name removed
    /// after the test (#88).
    func diskDefaults(_ launch: Launch) -> DiskDefaults {
        let (defaults, suite) = ThrowawayDefaults.make("SpeechServerPersistenceTests") { DiskDefaults(launch, suite: $0) }
        addTeardownBlock { ThrowawayDefaults.remove(suite) }
        return defaults
    }

    /// Buffered preferences over `disk`, the same way.
    func bufferedDefaults(_ disk: Disk, flushes: [Bool]) -> BufferedDefaults {
        let label = "SpeechServerPersistenceTests.buffered"
        let (defaults, suite) = ThrowawayDefaults.make(label) { BufferedDefaults(disk, flushes: flushes, suite: $0) }
        addTeardownBlock { ThrowawayDefaults.remove(suite) }
        return defaults
    }
    /// Every saved value and Keychain item, comparable across launches.
    func savedState(_ disk: Disk) -> [String: String] {
        var state: [String: String] = [:]
        for key in disk.keys {
            let value = disk.value(key)!
            if let data = value as? Data {
                state["defaults " + key] = "data " + data.base64EncodedString()
            } else if let text = value as? String {
                state["defaults " + key] = "string " + text
            } else {
                state["defaults " + key] = "\(type(of: value)) \(value)"
            }
        }
        for name in disk.itemNames { state["item " + name] = disk.item(name) }
        return state
    }
    static let unrelated = SpeechServer(id: "unrelated", host: "192.0.2.7", port: 19999)

    private func promptly<T>(_ what: String, _ work: () throws -> T) rethrows -> T {
        let started = Date()
        let result = try work()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "\(what) does not wait for the writer")
        return result
    }

    func testFirstRunWritesCurrentFormatWithAReentrantObserver() throws {
        try inPersistenceChild {
            let disk = Disk()
            disk.setValue("servers", SpeechServerSettingsStore.locationKey)
            let launch = Launch(disk)
            let first = app(launch)
            XCTAssertEqual(first.store.load(), SpeechServerSettings(location: .servers, servers: []))
            XCTAssertEqual(launch.log, ["set speech.engineLocation", "set speech.servers"])
            XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Data("[]".utf8))
            let next = Launch(disk)
            XCTAssertEqual(readApp(next).1, first.store.load())
            XCTAssertTrue(next.log.isEmpty)
        }
    }

    func testSweepKeepsOldRecordButStillCleansUnusedCurrentAccount() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let old = SpeechServerWriter.RecordedItem.legacyItem(of: "former")
            disk.setValue(try JSONEncoder().encode([old, .item("unused")]), SpeechServerWriter.itemsToCheckKey)
            disk.setItem(Self.firstKey, "server-unused")
            let launch = Launch(disk)
            let app = app(launch)
            let writer = SpeechServerWriter.owner(of: app.store)
            let done = expectation(description: "key sweep completed")
            writer.enqueue(keys: app.keys, { _ in }) { _ in done.fulfill() }
            wait(for: [done], timeout: 3)
            XCTAssertEqual(disk.itemNames, ["server-first"])
            XCTAssertEqual(try app.keys.loadKey(server: "first"), Self.firstKey)
            XCTAssertEqual(launch.log.filter { $0 == "key delete" }, ["key delete"])
            let data = try XCTUnwrap(disk.value(SpeechServerWriter.itemsToCheckKey) as? Data)
            XCTAssertEqual(try JSONDecoder().decode([SpeechServerWriter.RecordedItem].self, from: data), [old])
        }
    }

    func testASaveDuringAnotherSaveIsWrittenLast() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let launch = Launch(disk)
            let app = app(launch)
            let older = SpeechServerSettings(location: .servers, servers: [SpeechServer(id: "first", name: "Older",
                                                                                        host: Self.host, port: Self.port)])
            let newer = SpeechServerSettings(location: .thisMac, servers: [SpeechServer(id: "first", name: "Newer",
                                                                                        host: Self.host, port: Self.port)])
            launch.pause(before: "set speech.servers")
            let saved = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { try? app.store.save(older); saved.signal() }
            XCTAssertEqual(launch.paused.wait(timeout: .now() + 3), .success)
            try promptly("a second save") { try app.store.save(newer) }
            launch.resume.signal()
            XCTAssertEqual(saved.wait(timeout: .now() + 3), .success)
            XCTAssertEqual(app.store.load(), newer)
            XCTAssertEqual(SpeechServerSettingsStore(defaults: diskDefaults(Launch(disk))).load(), newer,
                           "the newest save is the one on disk")
        }
    }

    func testAWriterStoppedInsideAWriteBlocksNoOne() throws {
        try inPersistenceChild {
            let launch = Launch(try Disk.configured())
            let app = app(launch)
            var proposed = app.store.load()
            proposed.servers[0].name = "Updated"
            let wanted = proposed
            launch.pause(before: "set speech.servers")
            let saved = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { try? app.store.save(wanted); saved.signal() }
            XCTAssertEqual(launch.paused.wait(timeout: .now() + 3), .success)
            defer { launch.resume.signal() }
            XCTAssertEqual(promptly("a read") { app.store.load() }, wanted)
            XCTAssertTrue(promptly("a key check") { app.keys.hasKey(server: "first") })
            let main = expectation(description: "main queue answered")
            DispatchQueue.main.async { _ = app.store.load(); main.fulfill() }
            wait(for: [main], timeout: 1)
            launch.resume.signal()
            XCTAssertEqual(saved.wait(timeout: .now() + 3), .success)
        }
    }
}

extension SpeechServerPersistenceTests {
    /// Preferences with an in-memory cache over a `Disk`, like the real ones:
    /// every getter sees the cached writes, and only a `synchronize()` that
    /// returns true puts them on the disk. A relaunch (a new `Launch` over the
    /// same disk) loses what was never flushed. Writes post the change
    /// notification synchronously, like `DiskDefaults`.
    final class BufferedDefaults: ThrowawayDefaults.Suite {
        let disk: Disk
        private let lock = NSLock()
        private var cache: [String: Any]
        private var removed = Set<String>()
        private var flushes: [Bool]
        private(set) var barriers = 0

        /// `flushes`: what each `synchronize()` returns, in turn; the last one repeats.
        /// `suite`: a `ThrowawayDefaults` name; nothing is written to it.
        init?(_ disk: Disk, flushes: [Bool], suite: String) {
            self.disk = disk
            self.flushes = flushes
            self.cache = Dictionary(uniqueKeysWithValues: disk.keys.map { ($0, disk.value($0)!) })
            super.init(suiteName: suite)
        }

        override func object(forKey key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return cache[key] }
        override func string(forKey key: String) -> String? { object(forKey: key) as? String }
        override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }

        override func set(_ value: Any?, forKey key: String) {
            lock.lock(); cache[key] = value; removed.remove(key); lock.unlock()
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
        }

        override func removeObject(forKey key: String) {
            lock.lock(); cache[key] = nil; removed.insert(key); lock.unlock()
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
        }

        override func synchronize() -> Bool {
            lock.lock(); defer { lock.unlock() }
            barriers += 1
            let ok = flushes.count > 1 ? flushes.removeFirst() : (flushes.first ?? true)
            guard ok else { return false }
            for (key, value) in cache { disk.setValue(value, key) }
            for key in removed { disk.setValue(nil, key) }
            removed = []
            return true
        }
    }
}

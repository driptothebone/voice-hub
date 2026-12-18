import XCTest
@testable import VoiceCore

/// Unrecognized lists are never treated as absent, even across launches.
extension SpeechServerPersistenceTests {
    /// What `speech.servers` can hold that is not a list of servers.
    static let unreadableLists: [(name: String, value: Any)] = [
        ("malformed bytes", Data("{".utf8)),
        ("empty bytes", Data()),
        ("foreign schema version, another endpoint",
         Data(#"{"schema":999,"servers":[{"id":"foreign","host":"192.0.2.7","port":19999}]}"#.utf8)),
        ("a JSON object that is not a list", Data(#"{"servers":[]}"#.utf8)),
        ("an array of foreign records", Data(#"[{"foreign":true,"endpoint":"192.0.2.7"}]"#.utf8)),
        ("a list with a field of another type", Data(#"[{"id":"a","host":"192.0.2.7","port":"x"}]"#.utf8)),
        ("a string", "100.64.0.9"),
        ("an array", ["192.0.2.7", "198.51.100.7"] as [String]),
        ("a dictionary", ["host": "192.0.2.7", "port": "19999"] as [String: String]),
        ("a number", 7),
    ]

    /// Which saved values sit next to the list.
    enum Beside: CaseIterable { case nothingElse, choiceOnly }

    func unreadableListDisk(_ list: Any, beside: Beside) -> Disk {
        let disk = Disk()
        if beside == .choiceOnly { disk.setValue("servers", SpeechServerSettingsStore.locationKey) }
        disk.setValue(list, SpeechServerSettingsStore.serversKey)
        return disk
    }

    /// The saved value is the very one that was there: same type, same bytes
    /// or text. (Never compared by printed description.)
    func assertSameValue(_ saved: Any?, _ expected: Any, _ context: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        switch expected {
        case let data as Data:
            XCTAssertEqual(saved as? Data, data, context, file: file, line: line)
        case let text as String:
            XCTAssertEqual(saved as? String, text, context, file: file, line: line)
        case let number as Int:
            XCTAssertEqual(saved as? Int, number, context, file: file, line: line)
        case let array as [String]:
            XCTAssertEqual(saved as? [String], array, context, file: file, line: line)
        case let dictionary as [String: String]:
            XCTAssertEqual(saved as? [String: String], dictionary, context, file: file, line: line)
        default:
            XCTFail("unexpected expected value type: \(context)", file: file, line: line)
        }
    }

    /// Reading and trying to save an unreadable list leave its bytes intact.
    func assertFailsClosed(_ disk: Disk, list: Any, _ context: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        let before = savedState(disk)
        for run in ["first launch", "second launch"] {
            let launch = Launch(disk)
            let (app, settings) = readApp(launch)
            let tag = "\(context), \(run)"
            XCTAssertEqual(launch.log, [], "nothing written, moved or removed: \(tag)", file: file, line: line)
            XCTAssertEqual(savedState(disk), before, "every value and item as it was: \(tag)", file: file, line: line)
            assertSameValue(disk.value(SpeechServerSettingsStore.serversKey), list, "the list byte for byte: \(tag)",
                            file: file, line: line)
            XCTAssertEqual(settings, SpeechServerSettings(location: .thisMac, servers: []),
                           "speech runs on This Mac: \(tag)", file: file, line: line)
            XCTAssertTrue(app.store.savedListUnreadable, tag, file: file, line: line)
            XCTAssertTrue(app.store.launchNote?.contains("could not be read") ?? false,
                          "logged once per launch: \(tag)", file: file, line: line)
            XCTAssertEqual(app.store.load(), settings, tag, file: file, line: line)
            // A save never replaces it, and writes nothing.
            XCTAssertThrowsError(try app.store.save(SpeechServerSettings(location: .servers, servers: [
                SpeechServer(id: "new", host: "100.64.0.1")])), tag, file: file, line: line) {
                XCTAssertEqual($0 as? ServerSettingsError, .unreadableList, tag, file: file, line: line)
            }
            XCTAssertEqual(launch.log, [], "a refused save writes nothing: \(tag)", file: file, line: line)
            XCTAssertEqual(savedState(disk), before, tag, file: file, line: line)
        }
    }
    func testAnUnreadableListIsKept() throws {
        try inPersistenceChild(seconds: 60) {
            for list in Self.unreadableLists {
                for beside in Beside.allCases {
                    let disk = self.unreadableListDisk(list.value, beside: beside)
                    self.assertFailsClosed(disk, list: list.value, "\(list.name), \(beside)")
                }
            }
        }
    }

    /// Repeated reads of an unreadable list never write.
    func testReadingAnUnreadableListAgainAndAgainNeverWrites() throws {
        try inPersistenceChild {
            let disk = self.unreadableListDisk(Data("{".utf8), beside: .choiceOnly)
            let launch = Launch(disk)
            let (app, _) = readApp(launch)
            for _ in 0..<5 {
                _ = app.store.load()
            }
            XCTAssertEqual(launch.log, [])
        }
    }

    // MARK: Reset list is the only way it goes

    func testResetListIsTheOnlyPathThatReplacesAnUnreadableList() throws {
        try inPersistenceChild(seconds: 60) {
            for list in Self.unreadableLists {
                for beside in Beside.allCases {
                    let context = "\(list.name), \(beside)"
                    let disk = self.unreadableListDisk(list.value, beside: beside)
                    let (app, _) = readApp(Launch(disk))
                    let reset = Launch(disk)
                    let resetApp = self.app(reset)
                    XCTAssertTrue(resetApp.store.resetUnreadableList(), context)
                    XCTAssertEqual(reset.log, ["set speech.engineLocation", "set speech.servers"], context)
                    XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Data("[]".utf8), context)
                    XCTAssertEqual(disk.value(SpeechServerSettingsStore.locationKey) as? String, "this_mac", context)
                    XCTAssertFalse(resetApp.store.savedListUnreadable, context)
                    XCTAssertFalse(app.store.savedListUnreadable, context)
                    XCTAssertEqual(resetApp.store.load(), SpeechServerSettings(), context)
                    // Not unreadable any more: another reset does nothing.
                    let again = Launch(disk)
                    XCTAssertFalse(self.app(again).store.resetUnreadableList(), context)
                    XCTAssertEqual(again.log, [], context)
                    // A save works now.
                    let save = Launch(disk)
                    let saveApp = self.app(save)
                    XCTAssertNoThrow(try saveApp.store.save(SpeechServerSettings(location: .servers, servers: [
                        SpeechServer(id: "new", host: "100.64.0.1")])), context)
                    XCTAssertEqual(saveApp.store.load().servers.map(\.id), ["new"], context)
                }
            }
        }
    }

    /// Reset on a state that is not unreadable (absent list, readable list)
    /// writes nothing.
    func testResetListDoesNothingWhenTheListIsReadableOrAbsent() throws {
        try inPersistenceChild {
            let configured = Disk()
            let launch = Launch(configured)
            XCTAssertFalse(app(launch).store.resetUnreadableList())
            XCTAssertEqual(launch.log, [])
            let readable = Disk()
            readable.setValue(try JSONEncoder().encode([Self.unrelated]), SpeechServerSettingsStore.serversKey)
            let other = Launch(readable)
            XCTAssertFalse(app(other).store.resetUnreadableList())
            XCTAssertEqual(other.log, [])
        }
    }

    func testReadableAndAbsentListsAreNotUnreadable() throws {
        try inPersistenceChild {
            let absent = Launch(Disk())
            XCTAssertFalse(app(absent).store.savedListUnreadable)
            let empty = Disk()
            empty.setValue(Data("[]".utf8), SpeechServerSettingsStore.serversKey)
            XCTAssertFalse(app(Launch(empty)).store.savedListUnreadable)
            let configured = try Disk.configured()
            XCTAssertFalse(app(Launch(configured)).store.savedListUnreadable)
        }
    }

}

final class SpeechServersUnreadableListModelTests: XCTestCase {
    private var suiteName = ""
    private var defaults: TestDefaults!
    private var keys: MemoryServerKeyStore!
    private let foreign = Data(#"{"schema":999,"servers":[{"id":"foreign","host":"192.0.2.7","port":19999}]}"#.utf8)

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("SpeechServersUnreadableListModelTests") { TestDefaults(suite: $0, storage: .memory) }
        suiteName = throwaway.suite
        defaults = throwaway.defaults
        keys = MemoryServerKeyStore()
    }

    override func tearDown() {
        assertNothingReachedThePlatform(defaults)
        defaults = nil
        ThrowawayDefaults.remove(suiteName)
        super.tearDown()
    }

    private var store: SpeechServerSettingsStore { SpeechServerSettingsStore(defaults: defaults) }

    private func seed(_ list: Any) {
        defaults.set("servers", forKey: SpeechServerSettingsStore.locationKey)
        defaults.set(list, forKey: SpeechServerSettingsStore.serversKey)
    }

    private func makeModel() -> SpeechServersModel {
        SpeechServersModel(store: store, keyStore: keys)
    }

    func testSettingsSaysTheListCouldNotBeReadAndSpeechStaysOnThisMac() {
        let lists: [Any] = [foreign, Data("{".utf8), "text", ["a"], ["a": 1]]
        for list in lists {
            seed(list)
            let model = makeModel()
            XCTAssertTrue(model.listUnreadable)
            XCTAssertEqual(model.location, .thisMac)
            XCTAssertTrue(model.rows.isEmpty)
            XCTAssertFalse(store.load().usesServers)
            // Nothing can change it: not the choice, not the form, not Connect.
            model.setLocation(.servers)
            XCTAssertTrue(model.waitForSaves())
            XCTAssertEqual(model.location, .thisMac)
            model.startAdding()
            XCTAssertFalse(model.isEditing)
            model.hostText = "100.64.0.1"
            model.keyText = "vhk_abcd1234_testTokenNotUsedAnywhere0123456789"
            model.connect()
            XCTAssertTrue(model.waitForSaves())
            XCTAssertEqual(defaults.object(forKey: SpeechServerSettingsStore.locationKey) as? String, "servers")
            XCTAssertTrue(keys.keys.isEmpty, "no token saved")
            if let data = list as? Data {
                XCTAssertEqual(defaults.data(forKey: SpeechServerSettingsStore.serversKey), data, "kept byte for byte")
            }
            model.open()
            XCTAssertTrue(model.listUnreadable)
        }
    }

    func testResetListReplacesItAndTheModelRecovers() {
        seed(foreign)
        let model = makeModel()
        XCTAssertTrue(model.listUnreadable)
        model.resetList()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertFalse(model.listUnreadable)
        XCTAssertEqual(model.location, .thisMac)
        XCTAssertEqual(defaults.data(forKey: SpeechServerSettingsStore.serversKey), Data("[]".utf8))
        model.startAdding()
        XCTAssertTrue(model.isEditing, "the list can be changed again")
    }

    func testResetListDoesNothingOnAReadableList() throws {
        seed(try JSONEncoder().encode([SpeechServer(id: "a", host: "100.64.0.1")]))
        let model = makeModel()
        XCTAssertFalse(model.listUnreadable)
        model.resetList()
        XCTAssertTrue(model.waitForSaves())
        XCTAssertEqual(model.rows.map(\.id), ["a"])
        XCTAssertEqual(store.load().servers.map(\.id), ["a"])
    }
}

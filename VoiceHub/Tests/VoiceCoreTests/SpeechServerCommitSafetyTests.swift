import XCTest
import VoiceHubControl
@testable import VoiceCore

extension SpeechServerPersistenceTests {
    private func boundSettings(_ store: SpeechServerSettingsStore) throws -> SpeechServerSettings {
        var bound = store.load()
        try bound.bind("first", SpeechServerAddressRulesTests.verified())
        return bound
    }

    func testACommitWhoseFlushFailedReportsItAndKeepsThePreviousListAndView() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let list = disk.value(SpeechServerSettingsStore.serversKey) as? Data
            let defaults = bufferedDefaults(disk, flushes: [false])
            let store = SpeechServerSettingsStore(defaults: defaults)
            let viewBefore = store.load()
            let bound = try self.boundSettings(store)
            XCTAssertThrowsError(try store.commit(bound), "a failed flush is not a committed binding") {
                XCTAssertEqual($0 as? ServerSettingsError, .notSaved)
            }
            XCTAssertEqual(defaults.data(forKey: SpeechServerSettingsStore.serversKey), list,
                           "the cached list is rolled back too")
            XCTAssertEqual(store.load(), viewBefore, "the view is the previous one")
            XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, list)
            // After the app is gone, no launch finds the refused binding.
            for run in ["next launch", "the launch after"] {
                let next = Launch(disk)
                let (_, settings) = readApp(next)
                XCTAssertNil(settings.servers.first?.serverID, "\(run)")
                XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, list, "\(run)")
            }
        }
    }

    /// The control: the same commit with a flush that works is saved, and a
    /// relaunch reads it.
    func testACommitWhoseFlushWorksIsSavedAndASuccessfulControlsRelaunchReadsIt() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let defaults = bufferedDefaults(disk, flushes: [true])
            let store = SpeechServerSettingsStore(defaults: defaults)
            XCTAssertNoThrow(try store.commit(try self.boundSettings(store)))
            let next = Launch(disk)
            let (app, state) = readApp(next)
            XCTAssertEqual(state.server(id: "first")?.serverID, SpeechServerAddressRulesTests.serverID)
            XCTAssertEqual(try app.keys.loadKey(server: "first"), Self.firstKey)
        }
    }

    /// A list write that lands damaged once: the commit reports it and the
    /// previous list is put back, not the damaged bytes.
    func testADamagedBindingWritePutsThePreviousListBack() throws {
        try inPersistenceChild {
            let disk = try Disk.configured()
            let previous = try XCTUnwrap(disk.value(SpeechServerSettingsStore.serversKey) as? Data)
            let launch = Launch(disk)
            let app = self.app(launch)
            let bound = try self.boundSettings(app.store)
            let bad = Data("broken write".utf8)
            launch.garble["set speech.servers"] = bad
            let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                 object: app.defaults, queue: nil) { _ in
                if disk.value(SpeechServerSettingsStore.serversKey) as? Data == bad {
                    launch.garble.removeValue(forKey: "set speech.servers") // only this write is damaged
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            XCTAssertThrowsError(try app.store.commit(bound)) {
                XCTAssertEqual($0 as? ServerSettingsError, .notSaved)
            }
            XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, previous,
                           "notSaved leaves the previous list")
            XCTAssertEqual(app.store.load().servers.first?.serverID, nil)
            for run in ["next launch", "the launch after"] {
                let next = Launch(disk)
                let (_, settings) = readApp(next)
                XCTAssertNil(settings.servers.first?.serverID, "\(run)")
                XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, previous, "\(run)")
            }
            // The control: once the damage stops, the same commit takes.
            let again = Launch(disk)
            let retry = self.app(again)
            XCTAssertNoThrow(try retry.store.commit(try self.boundSettings(retry.store)))
            XCTAssertEqual(retry.store.load().servers.first?.serverID, SpeechServerAddressRulesTests.serverID)
        }
    }
}

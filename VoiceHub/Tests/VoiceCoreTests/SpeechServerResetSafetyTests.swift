import XCTest
@testable import VoiceCore

/// PR #93 review pass 2, Refs #80: every Reset write must survive its
/// persistence barrier, or restore the exact previous preferences and view.
extension SpeechServerPersistenceTests {
    private static let resetPrevious = Data(#"{"version":999,"servers":[]}"#.utf8)

    private func assertResetState(_ disk: Disk, _ previous: [String: Any], _ context: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(disk.keys, Set(previous.keys), context, file: file, line: line)
        for (key, value) in previous {
            assertSameValue(disk.value(key), value, "\(context), \(key)", file: file, line: line)
        }
        XCTAssertTrue(disk.itemNames.isEmpty, context, file: file, line: line)
    }

    func testReviewerOneTimeDamagedResetRetainsPreviousBytes() throws {
        try inPersistenceChild(seconds: 30) {
            for beside in Beside.allCases {
                let previous = Self.resetPrevious
                let disk = unreadableListDisk(previous, beside: beside)
                let launch = Launch(disk)
                let instance = app(launch)
                let bad = Data("broken reset write".utf8)
                launch.garble["set speech.servers"] = bad
                let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                    object: instance.defaults, queue: nil) { _ in
                    if disk.value(SpeechServerSettingsStore.serversKey) as? Data == bad {
                        launch.garble.removeValue(forKey: "set speech.servers")
                    }
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                XCTAssertFalse(instance.store.resetUnreadableList())
                XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, previous,
                    "failed Reset must retain the original bytes, beside \(beside)")
                assertFailsClosed(disk, list: previous, "one-time damage, \(beside)")
                XCTAssertTrue(instance.store.resetUnreadableList(), "successful retry after one-time failure")
                XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Data("[]".utf8))
            }
        }
    }

    func testReviewerResetFailedBarrierDoesNotClaimSuccess() throws {
        try inPersistenceChild(seconds: 30) {
            for beside in Beside.allCases {
                for flush in [false, true] {
                    let previous = Self.resetPrevious
                    let disk = unreadableListDisk(previous, beside: beside)
                    disk.setValue("servers", SpeechServerSettingsStore.locationKey)
                    let defaults = bufferedDefaults(disk, flushes: [flush])
                    let store = SpeechServerSettingsStore(defaults: defaults)
                    let view = store.load()
                    XCTAssertEqual(store.resetUnreadableList(), flush, "barrier \(flush), \(beside)")
                    let expected = flush ? Data("[]".utf8) : previous
                    XCTAssertEqual(defaults.data(forKey: SpeechServerSettingsStore.serversKey), expected, "cache")
                    XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, expected, "disk")
                    XCTAssertEqual(defaults.string(forKey: SpeechServerSettingsStore.locationKey), flush ? "this_mac" : "servers")
                    if !flush {
                        XCTAssertEqual(store.load(), view)
                        XCTAssertTrue(store.savedListUnreadable)
                        assertFailsClosed(disk, list: previous, "failed barrier, \(beside)")
                    } else {
                        for _ in 0..<2 {
                            let (again, settings) = readApp(Launch(disk))
                            XCTAssertFalse(again.store.savedListUnreadable)
                            XCTAssertEqual(settings, SpeechServerSettings())
                        }
                    }
                }
            }
        }
    }

    func testReviewerResetEveryWriteReadBackFailureRollsBackExactState() throws {
        try inPersistenceChild {
            for key in [SpeechServerSettingsStore.locationKey, SpeechServerSettingsStore.serversKey] {
                let disk = unreadableListDisk(Self.resetPrevious, beside: .choiceOnly)
                let previous = Dictionary(uniqueKeysWithValues: disk.keys.map { ($0, disk.value($0)!) })
                let launch = Launch(disk)
                launch.refuseOnce = ["set " + key]
                let instance = app(launch)
                XCTAssertFalse(instance.store.resetUnreadableList(), key)
                assertResetState(disk, previous, key)
                XCTAssertTrue(instance.store.savedListUnreadable, key)
                XCTAssertTrue(instance.store.resetUnreadableList(), key)
                XCTAssertEqual(instance.store.load(), SpeechServerSettings(), key)
            }
        }
    }

    private static let interruptedList = Data("damaged list write".utf8)

    /// Reset joins the one-writer exclusion: while another thread writes
    /// these settings, Reset writes nothing and says so (false).
    func testResetWhileAnotherThreadWritesTheseSettingsWritesNothing() throws {
        try inPersistenceChild(seconds: 20) {
            let disk = Disk()
            let launch = Launch(disk)
            let instance = app(launch)
            launch.pause(before: "set speech.servers")
            let saved = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? instance.store.save(SpeechServerSettings(location: .thisMac, servers: []))
                saved.signal()
            }
            XCTAssertEqual(launch.paused.wait(timeout: .now() + 5), .success, "the save is held before its list write")
            // Meanwhile the list became one this build cannot read (another process).
            disk.setValue(Self.interruptedList, SpeechServerSettingsStore.serversKey)
            let writes = launch.log.count
            XCTAssertFalse(instance.store.resetUnreadableList(), "another thread writes these settings")
            XCTAssertEqual(launch.log.count, writes, "Reset wrote nothing: \(launch.log)")
            launch.resume.signal()
            XCTAssertEqual(saved.wait(timeout: .now() + 5), .success)
        }
    }

    /// A save queued while Reset writes (here: from the observer) is
    /// written after a Reset that took, and dropped after a refused one,
    /// so the unreadable list Reset puts back is never saved over.
    func testASaveQueuedDuringResetIsWrittenAfterItOnlyWhenTheResetTook() throws {
        try inPersistenceChild(seconds: 20) {
            for refuseLast in [true, false] {
                let disk = unreadableListDisk(Self.interruptedList, beside: .choiceOnly)
                let launch = Launch(disk)
                let instance = app(launch)
                let queued = SpeechServerSettings(location: .servers, servers: [Self.unrelated])
                let once = NSLock()
                var fired = false
                let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                    object: instance.defaults, queue: nil) { _ in
                    guard disk.value(SpeechServerSettingsStore.serversKey) as? Data == Data("[]".utf8) else { return }
                    once.lock(); let first = !fired; fired = true; once.unlock()
                    if first { try? SpeechServerSettingsStore(defaults: instance.defaults).save(queued) }
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                // The list write queues the save; a refused choice makes the
                // subsequent read-back fail and exercises dropping that save.
                if refuseLast { launch.refuseOnce = ["set speech.engineLocation"] }
                XCTAssertEqual(instance.store.resetUnreadableList(), !refuseLast)
                if refuseLast {
                    XCTAssertEqual(disk.value(SpeechServerSettingsStore.serversKey) as? Data, Self.interruptedList,
                                   "the unreadable list put back is not saved over")
                    XCTAssertTrue(instance.store.savedListUnreadable)
                } else {
                    XCTAssertEqual(instance.store.load(), queued, "the newest save is written last")
                }
            }
        }
    }
}

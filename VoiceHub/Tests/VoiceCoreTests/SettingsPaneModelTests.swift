import XCTest
@testable import VoiceCore

/// The Settings pane's slow reads run off the main thread, so opening
/// Settings never waits on the disk (vh-perf).
final class SettingsPaneModelTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("settings-pane-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(count: 1234).write(to: root.appendingPathComponent("transcript-history.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel() -> SettingsPaneModel {
        SettingsPaneModel(storageRoot: root,
                          accessLog: ServerAccessLog(url: root.appendingPathComponent("server-access.jsonl")))
    }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 3) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testPrefetchMeasuresBeforeSettingsOpens() {
        let model = makeModel()
        model.prefetch()
        XCTAssertNil(model.storageBytes, "the walk never runs inside the call")
        spin { model.storageBytes != nil }
        XCTAssertEqual(model.storageBytes, AppStorageUsage.bytes(at: root))
    }

    func testStorageIsMeasuredOffTheMainThread() {
        let model = makeModel()
        XCTAssertNil(model.storageBytes, "unknown until measured, never a fake 0")
        model.open()
        XCTAssertNil(model.storageBytes, "the folder walk does not run inside open()")
        spin { model.storageBytes != nil }
        XCTAssertEqual(model.storageBytes, AppStorageUsage.bytes(at: root))
        model.close()
    }

    func testStorageRefreshPicksUpChanges() throws {
        let model = makeModel()
        model.refreshStorage()
        spin { model.storageBytes != nil }
        let before = try XCTUnwrap(model.storageBytes)
        try Data(count: 5000).write(to: root.appendingPathComponent("extra.bin"))
        model.refreshStorage()
        model.refreshStorage()   // overlapping requests coalesce into one more walk
        spin { model.storageBytes != before }
        XCTAssertEqual(model.storageBytes, AppStorageUsage.bytes(at: root))
    }

    func testAccessLogCountIsReadInTheBackground() throws {
        let model = makeModel()
        try Data("a\nb\nc\n".utf8).write(to: root.appendingPathComponent("server-access.jsonl"))
        model.refreshAccessLogCount()
        XCTAssertEqual(model.accessLogCount, 0)
        spin { model.accessLogCount == 3 }
        XCTAssertEqual(model.accessLogCount, 3)
    }
}

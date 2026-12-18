import XCTest
@testable import VoiceCore

extension SpeechServerPathRoutingTests {
    func testARoundThatAskedWithAReplacedKeyNeverSavesThatKeysName() throws {
        let hub = try hub(Self.lan)
        hub.infoKeyName = "desktop-old"
        var entry = Self.bound()
        entry.keyName = "desktop-old"
        let app = try app([entry])
        let store = app.store, keys = app.keys
        hub.whileAnsweringInfo = {
            _ = SpeechServerWriter.owner(of: store).perform(keys: keys) {
                SpeechServerEdits().replaceKey("entry-1", with: Self.otherKey, in: $0)
            }
        }
        let checked = try XCTUnwrap(app.saved)
        _ = offMain { app.paths.check(checked) }
        app.settle()
        let saved = try XCTUnwrap(app.saved)
        XCTAssertNotEqual(saved.keyItem, checked.keyItem, "the replacement took")
        XCTAssertEqual(try keys.loadKey(server: saved.keyAccount), Self.otherKey)
        XCTAssertNil(saved.keyName, "unknown: the round asked with the replaced key")
    }

    /// Control: a round with the key the entry still names learns its name.
    func testARoundWithTheCurrentKeyLearnsItsName() throws {
        let hub = try hub(Self.lan)
        hub.infoKeyName = "laptop-new"
        let app = try app([Self.bound()])
        _ = offMain { app.paths.check(app.saved!) }
        app.settle()
        XCTAssertEqual(app.saved?.keyName, "laptop-new")
    }
}

/// Finding 2's audit, the form (Edit → Key, the pane's pasted key): a new
/// key forgets the replaced key's name in the same write that switches to it.
final class SpeechServerKeyNameEditTests: XCTestCase {
    private let serverX = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private let host = "100.64.0.5"

    private func bound(_ id: String, keyName: String) -> SpeechServer {
        SpeechServer(id: id, name: "Studio", addresses: [ServerAddressRecord(host: host, network: .tailscale, source: .server)],
                     serverID: serverX, keyName: keyName)
    }

    func testAnEditWithANewKeyForgetsTheOldKeysNameInTheSameWrite() throws {
        let (defaults, suite) = ThrowawayDefaults.make("SpeechServerKeyNameEditTests") { TestDefaults(suite: $0, storage: .memory) }
        defer { assertNothingReachedThePlatform(defaults); ThrowawayDefaults.remove(suite) }
        let store = SpeechServerSettingsStore(defaults: defaults, notifications: NotificationCenter())
        try store.save(SpeechServerSettings(location: .servers, servers: [bound("a-1", keyName: "desktop-old")]))
        let keys = MemoryServerKeyStore(keys: ["a-1": "vhk_saved001_savedKeyOfAnEntryForTestsOnly012345"])
        let owner = SpeechServerWriter.owner(of: store)
        let newKey = ServerForm(name: "Studio", host: host, port: "8788", key: "vhk_new00001_aKeyPastedIntoTheForm0123456789")
        let entry = store.load().server(id: "a-1")
        let result = offMain { owner.perform(keys: keys) { SpeechServerEdits().save(newKey, editing: entry, hasSavedKey: true, in: $0) } }
        guard case .saved(let saved, _) = result else { return XCTFail("\(result)") }
        XCTAssertNotNil(saved.keyItem, "a new item")
        XCTAssertNil(saved.keyName, "unknown until a check of the new key says it")
        XCTAssertNil(store.load().server(id: "a-1")?.keyName)
        XCTAssertEqual(store.load().server(id: "a-1")?.serverID, serverX, "the binding stays")

        // Control: an edit that keeps the key keeps its name.
        try store.save(SpeechServerSettings(location: .servers, servers: [bound("b-2", keyName: "keep-me")]))
        let renameOnly = ServerForm(name: "Kitchen", host: host, port: "8788", key: "")
        let other = store.load().server(id: "b-2")
        let kept = offMain { owner.perform(keys: keys) { SpeechServerEdits().save(renameOnly, editing: other, hasSavedKey: true, in: $0) } }
        guard case .saved(let renamed, _) = kept else { return XCTFail("\(kept)") }
        XCTAssertEqual(renamed.name, "Kitchen")
        XCTAssertEqual(renamed.keyName, "keep-me")
    }
}

/// Remove's question in the pane names the key only by its verified name.
final class SpeechServerRemoveWarningTests: XCTestCase {
    func testTheRemoveWarningNamesOnlyAKnownKeyName() {
        var server = SpeechServer(id: "a-1", name: "Studio", addresses: [
            ServerAddressRecord(host: "100.64.0.5", network: .tailscale, source: .server),
        ], serverID: "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b", keyName: "laptop-new")
        XCTAssertTrue(SpeechServersModel.removeWarning(server).contains("voice-hub keys revoke laptop-new --yes"))
        server.keyName = nil
        let unknown = SpeechServersModel.removeWarning(server)
        XCTAssertTrue(unknown.contains("is not known"), unknown)
        XCTAssertTrue(unknown.contains("voice-hub keys list"), unknown)
        XCTAssertTrue(unknown.contains("voice-hub keys revoke <name> --yes"), unknown)
    }
}

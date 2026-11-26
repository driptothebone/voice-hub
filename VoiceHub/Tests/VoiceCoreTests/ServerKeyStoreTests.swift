#if canImport(Security)
import Security
import XCTest
@testable import VoiceCore

/// The speech servers' Keychain items (one per server, issue #80) and the old
/// single item, with the Keychain calls faked: these tests never read or write
/// the user's keychain (issue #51).
final class ServerKeyStoreTests: XCTestCase {
    /// A fake keychain holding any number of items, told apart by service and
    /// account like the real one, recording every query.
    private final class FakeKeychain {
        struct ItemID: Hashable {
            let service: String
            let account: String
        }

        var items: [ItemID: Data] = [:]
        var queries: [[String: Any]] = []
        var failWith: OSStatus?

        static func id(_ query: [String: Any]) -> ItemID {
            ItemID(service: query[kSecAttrService as String] as? String ?? "",
                   account: query[kSecAttrAccount as String] as? String ?? "")
        }

        func data(service: String, account: String) -> Data? {
            items[ItemID(service: service, account: account)]
        }

        var calls: KeychainCalls {
            KeychainCalls(
                add: { item in
                    self.queries.append(item)
                    if let status = self.failWith { return status }
                    let id = Self.id(item)
                    guard self.items[id] == nil else { return errSecDuplicateItem }
                    self.items[id] = item[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                update: { query, changes in
                    self.queries.append(query)
                    if let status = self.failWith { return status }
                    let id = Self.id(query)
                    guard self.items[id] != nil else { return errSecItemNotFound }
                    self.items[id] = changes[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                copy: { query in
                    self.queries.append(query)
                    if let status = self.failWith { return (status, nil) }
                    let id = Self.id(query)
                    guard let stored = self.items[id] else { return (errSecItemNotFound, nil) }
                    if query[kSecReturnData as String] as? Bool == true { return (errSecSuccess, stored as NSData) }
                    return (errSecSuccess, [kSecAttrAccount as String: id.account] as NSDictionary)
                },
                delete: { query in
                    self.queries.append(query)
                    if let status = self.failWith { return status }
                    let id = Self.id(query)
                    guard self.items[id] != nil else { return errSecItemNotFound }
                    self.items[id] = nil
                    return errSecSuccess
                })
        }
    }

    private let key = "vhk_abcd1234_keychainOnlySecret"
    private let otherKey = "vhk_efgh5678_secondServersSecret"
    private let service = "test.speech-servers"

    func testSaveLoadReplaceAndDelete() throws {
        let keychain = FakeKeychain()
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        XCTAssertNil(try store.loadKey(server: "a"))
        XCTAssertFalse(store.hasKey(server: "a"))

        try store.saveKey("  \(key)\n", server: "a")
        XCTAssertEqual(keychain.data(service: service, account: KeychainServerKeyStore.account(server: "a")),
                       Data(key.utf8), "saved trimmed")
        XCTAssertEqual(try store.loadKey(server: "a"), key)
        XCTAssertTrue(store.hasKey(server: "a"))

        try store.saveKey("vhk_abcd1234_replaced", server: "a")
        XCTAssertEqual(try store.loadKey(server: "a"), "vhk_abcd1234_replaced")

        try store.deleteKey(server: "a")
        XCTAssertNil(try store.loadKey(server: "a"))
        XCTAssertNoThrow(try store.deleteKey(server: "a"), "deleting a missing key is fine")
    }

    func testEachServerHasItsOwnItem() throws {
        let keychain = FakeKeychain()
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        XCTAssertNotEqual(KeychainServerKeyStore.account(server: "a"), KeychainServerKeyStore.account(server: "b"))

        try store.saveKey(key, server: "a")
        try store.saveKey(otherKey, server: "b")
        XCTAssertEqual(keychain.items.count, 2)
        XCTAssertEqual(try store.loadKey(server: "a"), key)
        XCTAssertEqual(try store.loadKey(server: "b"), otherKey)
        XCTAssertNil(try store.loadKey(server: "c"), "a server with no key reads nothing, not another's")

        try store.saveKey("vhk_abcd1234_replaced", server: "a")
        XCTAssertEqual(try store.loadKey(server: "b"), otherKey, "replacing one key leaves the other")

        try store.deleteKey(server: "a")
        XCTAssertFalse(store.hasKey(server: "a"))
        XCTAssertTrue(store.hasKey(server: "b"), "removing one server's key leaves the other's")
        XCTAssertEqual(try store.loadKey(server: "b"), otherKey)
    }

    func testEveryQueryNamesOneGenericPasswordOfThisServer() throws {
        let keychain = FakeKeychain()
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        try store.saveKey(key, server: "abc")
        _ = try store.loadKey(server: "abc")
        _ = store.hasKey(server: "abc")
        try store.deleteKey(server: "abc")
        XCTAssertFalse(keychain.queries.isEmpty)
        for query in keychain.queries {
            XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(query[kSecAttrService as String] as? String, service)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, KeychainServerKeyStore.account(server: "abc"))
            XCTAssertNil(query[kSecAttrSynchronizable as String], "never synced to iCloud")
        }
        XCTAssertTrue(KeychainServerKeyStore.defaultService.hasSuffix(".speech-servers"))
    }

    func testPresenceCheckNeverAsksForTheSecret() throws {
        let keychain = FakeKeychain()
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        try store.saveKey(key, server: "a")
        keychain.queries = []
        XCTAssertTrue(store.hasKey(server: "a"))
        XCTAssertEqual(keychain.queries.count, 1)
        XCTAssertNil(keychain.queries[0][kSecReturnData as String])
    }

    func testAnInvalidKeyNeverReachesTheKeychain() {
        let keychain = FakeKeychain()
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        XCTAssertThrowsError(try store.saveKey("has a space", server: "a")) {
            XCTAssertEqual($0 as? ServerKeyStoreError, .invalidKey)
        }
        XCTAssertTrue(keychain.queries.isEmpty)
    }

    func testKeychainFailuresCarryOnlyTheStatus() {
        let keychain = FakeKeychain()
        keychain.failWith = errSecInteractionNotAllowed
        let store = KeychainServerKeyStore(service: service, calls: keychain.calls)
        XCTAssertThrowsError(try store.saveKey(key, server: "a")) { error in
            XCTAssertEqual(error as? ServerKeyStoreError, .keychain(status: errSecInteractionNotAllowed))
            XCTAssertFalse(String(describing: error).contains("keychainOnlySecret"))
        }
        XCTAssertThrowsError(try store.loadKey(server: "a"))
        XCTAssertThrowsError(try store.deleteKey(server: "a"))
        XCTAssertFalse(store.hasKey(server: "a"))
    }

    func testDoctorReportsTheKeychainItemWithoutTheKey() {
        let without = DoctorPermissions.report(microphone: "granted", accessibility: "granted", automation: 0,
                                               firewallOutput: nil, stealthOutput: nil)
        XCTAssertEqual(without["keychain"]?["status"], "not_used")
        let with = DoctorPermissions.report(microphone: "granted", accessibility: "granted", automation: 0,
                                            firewallOutput: nil, stealthOutput: nil, serverKeySaved: true)
        XCTAssertEqual(with["keychain"]?["status"], "used")
        XCTAssertNotNil(with["keychain"]?["note"]?.stringValue)
        XCTAssertFalse(with.encodedString().contains("vhk_"))
    }
}
#endif

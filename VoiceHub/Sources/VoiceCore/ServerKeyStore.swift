import Foundation
#if canImport(Security)
import Security
#endif

// Speech servers' API keys (issue #80). Each server in the list has its own
// key, a Voice Hub named key with the stt and tts scopes that its server
// issued for this Mac (`voice-hub --yes pair <name>` on the server). Keys live
// only in the macOS Keychain, one item per server, named after the server's
// id. They are never written to UserDefaults, files, logs, diagnostics or
// error messages, and never shown again after saving.

/// The keys of the servers in the list, by server id (`SpeechServer.id`).
protocol ServerKeyStore: AnyObject {
    func loadKey(server: String) throws -> String?
    func saveKey(_ key: String, server: String) throws
    func deleteKey(server: String) throws
    func hasKey(server: String) -> Bool
}

enum ServerKeyStoreError: Error, Equatable, CustomStringConvertible {
    case invalidKey
    /// A Keychain call failed with this `OSStatus`. Never carries the key.
    case keychain(status: Int32)

    var description: String {
        switch self {
        case .invalidKey: return "invalid server API key"
        case .keychain(let status): return "Keychain error \(status)"
        }
    }
}

enum ServerKeyFormat {
    static let maximumLength = 512

    /// The key without surrounding spaces, or nil when it is empty, too long or
    /// contains anything but visible ASCII (it goes into an HTTP header).
    /// Voice Hub keys look like `vhk_<id>_<random>`, but a server started with
    /// `VOICEHUB_SERVER_TOKEN` accepts any token, so the prefix is not required.
    static func normalized(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= maximumLength,
              key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return key
    }
}

#if canImport(Security)
/// The four Keychain calls, replaceable so tests never touch the user's keychain.
struct KeychainCalls {
    var add: ([String: Any]) -> OSStatus
    var update: (_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    var copy: ([String: Any]) -> (status: OSStatus, result: AnyObject?)
    var delete: ([String: Any]) -> OSStatus

    static let system = KeychainCalls(
        add: { SecItemAdd($0 as CFDictionary, nil) },
        update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
        copy: { query in
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result)
        },
        delete: { SecItemDelete($0 as CFDictionary) })
}

/// One generic-password item in the login keychain.
final class KeychainKeyItem {
    let service: String
    let account: String
    private let label: String
    private let calls: KeychainCalls

    init(service: String, account: String, label: String, calls: KeychainCalls = .system) {
        self.service = service
        self.account = account
        self.label = label
        self.calls = calls
    }

    private var itemQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func loadKey() throws -> String? {
        var query = itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = calls.copy(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ServerKeyStoreError.keychain(status: status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else { return nil }
        return ServerKeyFormat.normalized(text)
    }

    func saveKey(_ key: String) throws {
        guard let key = ServerKeyFormat.normalized(key) else { throw ServerKeyStoreError.invalidKey }
        let data = Data(key.utf8)
        let status = calls.update(itemQuery, [kSecValueData as String: data])
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw ServerKeyStoreError.keychain(status: status) }
        var item = itemQuery
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = label
        let added = calls.add(item)
        guard added == errSecSuccess else { throw ServerKeyStoreError.keychain(status: added) }
    }

    func deleteKey() throws {
        let status = calls.delete(itemQuery)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ServerKeyStoreError.keychain(status: status)
        }
    }

    /// Asks for the item's attributes only; the secret itself is not read.
    func hasKey() -> Bool {
        var query = itemQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return calls.copy(query).status == errSecSuccess
    }
}

/// One Keychain item per server: account `server-<id>`. The service name
/// follows the bundle id, so a candidate build never reads the installed
/// app's keys.
final class KeychainServerKeyStore: ServerKeyStore {
    static let shared = KeychainServerKeyStore()
    private let lock = NSLock()
    static var bundlePrefix: String { Bundle.main.bundleIdentifier ?? "com.driptothebone.voicehub" }
    static var defaultService: String { bundlePrefix + ".speech-servers" }

    static func account(server: String) -> String { "server-\(server)" }

    private let service: String
    private let calls: KeychainCalls

    init(service: String = KeychainServerKeyStore.defaultService, calls: KeychainCalls = .system) {
        self.service = service
        self.calls = calls
    }

    func item(server: String) -> KeychainKeyItem {
        KeychainKeyItem(service: service, account: Self.account(server: server),
                        label: "Voice Hub speech server API key", calls: calls)
    }

    func loadKey(server: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return try item(server: server).loadKey()
    }
    func saveKey(_ key: String, server: String) throws {
        lock.lock(); defer { lock.unlock() }
        try item(server: server).saveKey(key)
    }
    func deleteKey(server: String) throws {
        lock.lock(); defer { lock.unlock() }
        try item(server: server).deleteKey()
    }
    func hasKey(server: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return item(server: server).hasKey()
    }
}

#endif

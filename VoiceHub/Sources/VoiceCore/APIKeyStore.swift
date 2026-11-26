#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // swift-crypto: the same API on Linux
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(Security)
import Security
#endif

#if canImport(Darwin)
private let systemWrite = Darwin.write
private let systemRename = Darwin.rename
#elseif canImport(Glibc)
private let systemWrite = Glibc.write
private let systemRename = Glibc.rename
#endif

/// A named API key as Voice Hub keeps it. The secret itself is never stored:
/// only a random salt and the HMAC-SHA256 of the full token under that salt.
/// Revoked keys stay in the list as tombstones, so the list and the access log
/// can still name them.
struct APIKey: Equatable {
    var id: String
    var name: String
    /// Sorted, never empty for a key created by Voice Hub.
    var scopes: [APIScope]
    var createdAt: Date
    var expiresAt: Date?
    var revokedAt: Date?
    var salt: Data
    var hash: Data
    /// Imported from the old single access token (`server.token`).
    var legacy: Bool = false
    /// From `VOICEHUB_SERVER_TOKEN`: lives in memory for this launch only.
    var ephemeral: Bool = false
    var lastUsedAt: Date?
    /// The network kind of the last allowed request ("loopback", "lan", "tailscale").
    var lastClient: String?

    func status(at now: Date) -> APIKeyStatus {
        if revokedAt != nil { return .revoked }
        if let expiresAt, expiresAt <= now { return .expired }
        return .active
    }

    /// Not revoked, not expired, and allowed to do something.
    func isUsable(at now: Date) -> Bool {
        status(at: now) == .active && !scopes.isEmpty
    }

    var caller: APICaller { .key(id: id, name: name, scopes: Set(scopes)) }

    /// Whether `token` is this key's secret. Constant-time digest compare.
    func matches(_ token: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(hash, authenticating: Data(token.utf8),
                                               using: SymmetricKey(data: salt))
    }

    /// Cheap prefilter: a `vhk_` token names its key id, so only that key (plus
    /// the imported legacy token and the launch override, whose secrets have
    /// no fixed shape) needs the HMAC.
    func isCandidate(for token: String) -> Bool {
        if legacy || ephemeral { return true }
        return APIKeySecret.keyID(in: token) == id
    }
}

enum APIKeyStatus: String {
    case active, expired, revoked
}

enum APIKeyStoreError: Error, Equatable {
    case invalidName(String)
    case duplicateName(String)
    case invalidScopes
    case expiryInPast
    case notFound(String)
    case notEditable(String)
    case randomUnavailable
    case saveFailed(String)

    /// Plain English for the CLI and the Settings form.
    var message: String {
        switch self {
        case .invalidName(let reason): return reason
        case .duplicateName(let name): return "A key named \(name) already exists. Pick another name."
        case .invalidScopes: return "Choose at least one scope: stt, tts."
        case .expiryInPast: return "The expiry date is in the past."
        case .notFound(let key): return "No API key named \(key)."
        case .notEditable(let name):
            return "\(name) comes from VOICEHUB_SERVER_TOKEN for this launch only, so it can't be renamed."
        case .randomUnavailable: return "macOS could not generate a random key. Try again."
        case .saveFailed(let reason): return "Could not save the API keys: \(reason)"
        }
    }
}

/// The secret format: `vhk_` + the 8-hex key id + `_` + 43 base64url characters
/// (32 random bytes). The id lets the server find the key without trying every
/// hash; the random part is the secret.
enum APIKeySecret {
    static let prefix = "vhk_"
    static let idLength = 8
    static let secretLength = 43

    static func make(id: String, random: Data) -> String {
        prefix + id + "_" + base64URL(random)
    }

    /// The key id a well-formed `vhk_` token names, else nil.
    static func keyID(in token: String) -> String? {
        let bytes = Array(token.utf8)
        let idStart = prefix.utf8.count
        let separator = idStart + idLength
        guard bytes.count == separator + 1 + secretLength,
              token.hasPrefix(prefix), bytes[separator] == UInt8(ascii: "_") else { return nil }
        let id = bytes[idStart..<separator]
        guard id.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let body = bytes[(separator + 1)...]
        guard body.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                                || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }) else { return nil }
        return String(decoding: id, as: UTF8.self)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomBytes(_ count: Int) -> Data? {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { return nil }
        #else
        // Linux: the standard library's generator reads getrandom(2), the
        // kernel CSPRNG (the same source swift-crypto uses).
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = generator.next() }
        #endif
        return Data(bytes)
    }

    static func digest(of token: String, salt: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: SymmetricKey(data: salt)))
    }
}

/// Named API keys for the HTTP API (spec §4). Thread-safe: the listener reads
/// it on its accept queue for every request while Settings and the control
/// channel change it on the main thread.
///
/// The file (`<appSupport>/api-keys.json`, mode 0600, replaced atomically)
/// holds ids, names, scopes, dates, salts and hashes — never a secret. Last-use
/// details change on every allowed request, so they are kept in memory and
/// written at most once a minute, with every other save, and at quit.
final class APIKeyStore {
    static let fileName = "api-keys.json"
    static var defaultURL: URL {
        URL(fileURLWithPath: Paths.appSupportDir).appendingPathComponent(fileName)
    }
    static let legacyKeyName = "legacy-shared-token"
    static let environmentKeyID = "env"
    static let environmentKeyName = "env-override"
    static let maximumNameLength = 64
    /// Longest gap between writes of last-use details.
    static let flushInterval: TimeInterval = 60
    static let legacyTokenKey = "server.token"
    static let legacyMigratedKey = "server.legacyTokenMigrated"
    static let requireLocalKeyKey = "server.requireKeyLocal"
    private static let schema = 1

    let url: URL
    private let log: (String) -> Void
    private let lock = NSLock()
    /// Every file write happens here, so writes never interleave.
    private let io = DispatchQueue(label: "voicehub.api-keys.io")
    private var keys: [APIKey] = []
    private var environmentKey: APIKey?
    private var dirty = false
    private var lastWrite = Date.distantPast
    private var _revision = 0
    /// False when the file was written by a newer Voice Hub: never overwrite it.
    private var writable = true

    init(url: URL, environment: [String: String] = [:], now: Date = Date(),
         log: @escaping (String) -> Void = { _ in }) {
        self.url = url
        self.log = log
        load()
        let token = NetworkLaunchOverrides.token(environment: environment, stored: nil)
        if !token.isEmpty, let salt = APIKeySecret.randomBytes(16) {
            environmentKey = APIKey(
                id: Self.environmentKeyID, name: Self.environmentKeyName, scopes: APIScope.allCases.sorted(),
                createdAt: Self.wholeSeconds(now), expiresAt: nil, revokedAt: nil, salt: salt,
                hash: APIKeySecret.digest(of: token, salt: salt), ephemeral: true)
        }
    }

    // MARK: - Reading

    /// Persisted keys (tombstones included) then the launch override, oldest first.
    func all() -> [APIKey] {
        lock.lock(); defer { lock.unlock() }
        return allLocked()
    }

    /// Bumped on every change, including last-use updates.
    var revision: Int {
        lock.lock(); defer { lock.unlock() }
        return _revision
    }

    /// A key that can open the Local network / Tailscale listeners.
    func hasUsableRemoteKey(now: Date = Date()) -> Bool {
        all().contains { $0.isUsable(at: now) }
    }

    /// Finds the key a person named, in this order: a key that is not revoked
    /// with that name (any case; there is at most one), then the key with that
    /// id, then the newest revoked key with that name. The name comes first
    /// because it is what people type: a key may be named like another key's
    /// id (or "env", the launch override's id), and `keys revoke <name>` must
    /// then act on the key with that name, never on a different one.
    func key(matching nameOrID: String) -> APIKey? {
        let wanted = nameOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        let keys = all()
        let named = keys.filter { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        if let live = named.first(where: { $0.revokedAt == nil }) { return live }
        if let byID = keys.first(where: { $0.id == wanted.lowercased() }) { return byID }
        return named.max(by: { ($0.revokedAt ?? .distantPast) < ($1.revokedAt ?? .distantPast) })
    }

    // MARK: - Changing

    /// Creates a key and returns it with its secret. The secret is not kept.
    /// `replacing` (a device paired again, #96) first revokes the saved key
    /// that is not revoked and has this name, in the same write: on a failed
    /// save neither change is kept. The launch override is never replaced.
    func create(name rawName: String, scopes rawScopes: [APIScope], expiresAt: Date?,
                replacing: Bool = false, now: Date = Date()) throws -> (key: APIKey, secret: String) {
        let name = try Self.validName(rawName)
        let scopes = Array(Set(rawScopes)).sorted()
        guard !scopes.isEmpty else { throw APIKeyStoreError.invalidScopes }
        if let expiresAt, expiresAt <= now { throw APIKeyStoreError.expiryInPast }
        guard let salt = APIKeySecret.randomBytes(16), let random = APIKeySecret.randomBytes(32) else {
            throw APIKeyStoreError.randomUnavailable
        }
        return try mutate { keys in
            if replacing, let index = keys.firstIndex(where: {
                $0.revokedAt == nil && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
                keys[index].revokedAt = Self.wholeSeconds(now)
            }
            guard !Self.nameTaken(name, in: keys + [self.environmentKey].compactMap { $0 }, except: nil) else {
                throw APIKeyStoreError.duplicateName(name)
            }
            var id = ""
            repeat {
                guard let bytes = APIKeySecret.randomBytes(4) else { throw APIKeyStoreError.randomUnavailable }
                id = bytes.map { String(format: "%02x", $0) }.joined()
            } while keys.contains(where: { $0.id == id })
            let secret = APIKeySecret.make(id: id, random: random)
            let key = APIKey(id: id, name: name, scopes: scopes, createdAt: Self.wholeSeconds(now),
                             expiresAt: expiresAt.map(Self.wholeSeconds), revokedAt: nil, salt: salt,
                             hash: APIKeySecret.digest(of: secret, salt: salt))
            keys.append(key)
            return (key, secret)
        }
    }

    /// Revokes the key a person named (`key(matching:)`); the others keep
    /// working. Revoking twice is fine.
    func revoke(_ nameOrID: String, now: Date = Date()) throws -> APIKey {
        guard let target = key(matching: nameOrID) else { throw APIKeyStoreError.notFound(nameOrID) }
        return try revoke(target, as: nameOrID, now: now)
    }

    /// Revokes the key with exactly this id, for callers that hold the key
    /// itself (Settings' Revoke button). Never a lookup by name: another key
    /// may be named like this id, or "env", and must not be revoked instead.
    func revoke(id: String, now: Date = Date()) throws -> APIKey {
        guard let target = all().first(where: { $0.id == id }) else { throw APIKeyStoreError.notFound(id) }
        return try revoke(target, as: id, now: now)
    }

    private func revoke(_ target: APIKey, as nameOrID: String, now: Date) throws -> APIKey {
        if target.revokedAt != nil { return target }
        if target.ephemeral {
            // In memory only: VOICEHUB_SERVER_TOKEN brings it back at the next launch.
            lock.lock()
            environmentKey?.revokedAt = Self.wholeSeconds(now)
            _revision += 1
            let revoked = environmentKey ?? target
            lock.unlock()
            return revoked
        }
        return try mutate { keys in
            guard let index = keys.firstIndex(where: { $0.id == target.id }) else {
                throw APIKeyStoreError.notFound(nameOrID)
            }
            keys[index].revokedAt = Self.wholeSeconds(now)
            return keys[index]
        }
    }

    func rename(_ nameOrID: String, to rawName: String) throws -> APIKey {
        let name = try Self.validName(rawName)
        guard let target = key(matching: nameOrID) else { throw APIKeyStoreError.notFound(nameOrID) }
        guard !target.ephemeral else { throw APIKeyStoreError.notEditable(target.name) }
        return try mutate { keys in
            guard let index = keys.firstIndex(where: { $0.id == target.id }) else {
                throw APIKeyStoreError.notFound(nameOrID)
            }
            let others = keys + [self.environmentKey].compactMap { $0 }
            guard !Self.nameTaken(name, in: others, except: target.id) else {
                throw APIKeyStoreError.duplicateName(name)
            }
            keys[index].name = name
            return keys[index]
        }
    }

    /// Notes an allowed request. Memory only; written by `flushIfDue`/`flush`.
    func recordUse(id: String, client: ClientNetworkKind, now: Date = Date()) {
        lock.lock()
        let stamp = Self.wholeSeconds(now)
        if let index = keys.firstIndex(where: { $0.id == id }) {
            keys[index].lastUsedAt = stamp
            keys[index].lastClient = client.rawValue
            dirty = true
        } else if environmentKey?.id == id {
            environmentKey?.lastUsedAt = stamp
            environmentKey?.lastClient = client.rawValue
        }
        _revision += 1
        let due = dirty && now.timeIntervalSince(lastWrite) >= Self.flushInterval
        lock.unlock()
        if due { io.async { [weak self] in self?.writeIfDirty() } }
    }

    /// Writes pending last-use details when the last write is a minute old.
    func flushIfDue(now: Date = Date()) {
        lock.lock()
        let due = dirty && now.timeIntervalSince(lastWrite) >= Self.flushInterval
        lock.unlock()
        if due { io.async { [weak self] in self?.writeIfDirty() } }
    }

    /// Writes pending last-use details now (app quit).
    func flush() {
        io.sync { writeIfDirty() }
    }

    // MARK: - Legacy token migration

    /// Once per install: turn the old shared access token into the key
    /// `legacy-shared-token` and require a key from this Mac too (the old token
    /// was required there as well, so callers see no change). Returns true when
    /// a token was imported. A failed save leaves the token for the next launch
    /// and still requires a key from this Mac: keyless callers were refused
    /// while the token was set, and must not get in just because it could not
    /// be imported yet.
    @discardableResult
    func migrateLegacyToken(defaults: UserDefaults, now: Date = Date()) -> Bool {
        guard !defaults.bool(forKey: Self.legacyMigratedKey) else { return false }
        let token = (defaults.string(forKey: Self.legacyTokenKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            defaults.set(true, forKey: Self.legacyMigratedKey)
            return false
        }
        func keepRequiringAKey(_ reason: String) -> Bool {
            defaults.set(true, forKey: Self.requireLocalKeyKey)
            log("API keys: could not import the old access token (\(reason)); "
                + "\"Require a key from this Mac too\" is on until it is imported; will retry at next launch")
            return false
        }
        guard let salt = APIKeySecret.randomBytes(16) else {
            return keepRequiringAKey(APIKeyStoreError.randomUnavailable.message)
        }
        do {
            let name: String = try mutate { keys in
                var name = Self.legacyKeyName
                var suffix = 2
                while Self.nameTaken(name, in: keys, except: nil) {
                    name = "\(Self.legacyKeyName)-\(suffix)"
                    suffix += 1
                }
                var id = ""
                repeat {
                    guard let bytes = APIKeySecret.randomBytes(4) else { throw APIKeyStoreError.randomUnavailable }
                    id = bytes.map { String(format: "%02x", $0) }.joined()
                } while keys.contains(where: { $0.id == id })
                keys.append(APIKey(id: id, name: name, scopes: APIScope.allCases.sorted(),
                                   createdAt: Self.wholeSeconds(now), expiresAt: nil, revokedAt: nil,
                                   salt: salt, hash: APIKeySecret.digest(of: token, salt: salt), legacy: true))
                return name
            }
            defaults.set(true, forKey: Self.requireLocalKeyKey)
            defaults.removeObject(forKey: Self.legacyTokenKey)
            defaults.set(true, forKey: Self.legacyMigratedKey)
            log("API keys: imported the old access token as the key \(name); "
                + "\"Require a key from this Mac too\" is now on, so existing callers keep working")
            return true
        } catch {
            return keepRequiringAKey((error as? APIKeyStoreError)?.message ?? "\(error)")
        }
    }

    // MARK: - Rules

    static func validName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maximumNameLength else {
            throw APIKeyStoreError.invalidName("A key name needs 1 to \(maximumNameLength) characters.")
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard name.allSatisfy({ allowed.contains($0) }) else {
            throw APIKeyStoreError.invalidName("Use only letters, digits, dots, dashes and underscores in a key name.")
        }
        return name
    }

    /// Names are unique among keys that are not revoked, ignoring case.
    private static func nameTaken(_ name: String, in keys: [APIKey], except id: String?) -> Bool {
        keys.contains { $0.revokedAt == nil && $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    // MARK: - Storage

    private func allLocked() -> [APIKey] {
        keys + [environmentKey].compactMap { $0 }
    }

    /// Applies `change` to the persisted keys and saves; on a failed save the
    /// keys return to what they were and the error is thrown.
    private func mutate<T>(_ change: (inout [APIKey]) throws -> T) throws -> T {
        lock.lock()
        guard writable else {
            lock.unlock()
            throw APIKeyStoreError.saveFailed("the key file was written by a newer Voice Hub")
        }
        let before = keys
        let result: T
        do {
            result = try change(&keys)
        } catch {
            keys = before
            lock.unlock()
            throw error
        }
        _revision += 1
        lock.unlock()
        do {
            try io.sync { try writeNow() }
        } catch {
            lock.lock(); keys = before; _revision += 1; lock.unlock()
            throw APIKeyStoreError.saveFailed(error.localizedDescription)
        }
        return result
    }

    /// Runs on `io`.
    private func writeIfDirty() {
        lock.lock(); let pending = dirty && writable; lock.unlock()
        guard pending else { return }
        do { try writeNow() } catch { log("API keys: could not save last-use details: \(error.localizedDescription)") }
    }

    /// Runs on `io`. Snapshots the keys under the lock so the newest state is
    /// what lands on disk.
    private func writeNow() throws {
        lock.lock()
        let file = StoredFile(schema: Self.schema, keys: keys.map(StoredKey.init))
        dirty = false
        lastWrite = Date()
        lock.unlock()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try Self.writeAtomically(try encoder.encode(file), to: url)
        } catch {
            lock.lock(); dirty = true; lock.unlock()
            throw error
        }
    }

    private func load() {
        guard let data = FileManager.default.contents(atPath: url.path) else { return }
        // Keep the file private even if something loosened it.
        chmod(url.path, 0o600)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let schema = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["schema"] as? Int,
           schema > Self.schema {
            writable = false
            log("API keys: \(url.lastPathComponent) was written by a newer Voice Hub; keys are off until it is updated")
            return
        }
        do {
            let file = try decoder.decode(StoredFile.self, from: data)
            keys = file.keys.compactMap { $0.key }
        } catch {
            // Unreadable: set it aside instead of overwriting it, and start with
            // no keys (remote access stays closed until a key is created).
            let aside = url.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: url, to: aside)
            log("API keys: \(url.lastPathComponent) could not be read; moved it aside and started with no keys")
        }
    }

    /// Creates a 0600 temporary file next to `url`, writes it fully, then
    /// renames it over `url`, so readers never see a partial file.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var renamed = false
        defer { if !renamed { unlink(temporary.path) } }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            failure = data.withUnsafeBytes { buffer -> Int32 in
                var offset = 0
                while offset < buffer.count {
                    let written = systemWrite(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return errno
                    }
                    offset += written
                }
                return 0
            }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure != 0 { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        guard systemRename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }

    // MARK: - File format (schema 1)

    private struct StoredFile: Codable {
        var schema: Int
        var keys: [StoredKey]
    }

    private struct StoredKey: Codable {
        var id: String
        var name: String
        var scopes: [String]
        var createdAt: Date
        var expiresAt: Date?
        var revokedAt: Date?
        var salt: String
        var hash: String
        var legacy: Bool
        var lastUsedAt: Date?
        var lastClient: String?

        enum CodingKeys: String, CodingKey {
            case id, name, scopes, salt, hash, legacy
            case createdAt = "created_at", expiresAt = "expires_at", revokedAt = "revoked_at"
            case lastUsedAt = "last_used_at", lastClient = "last_client"
        }

        init(_ key: APIKey) {
            id = key.id
            name = key.name
            scopes = key.scopes.map(\.rawValue)
            createdAt = key.createdAt
            expiresAt = key.expiresAt
            revokedAt = key.revokedAt
            salt = key.salt.base64EncodedString()
            hash = key.hash.map { String(format: "%02x", $0) }.joined()
            legacy = key.legacy
            lastUsedAt = key.lastUsedAt
            lastClient = key.lastClient
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            scopes = try c.decode([String].self, forKey: .scopes)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
            revokedAt = try c.decodeIfPresent(Date.self, forKey: .revokedAt)
            salt = try c.decode(String.self, forKey: .salt)
            hash = try c.decode(String.self, forKey: .hash)
            legacy = try c.decodeIfPresent(Bool.self, forKey: .legacy) ?? false
            lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
            lastClient = try c.decodeIfPresent(String.self, forKey: .lastClient)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(scopes, forKey: .scopes)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(expiresAt, forKey: .expiresAt)       // explicit null when absent
            try c.encode(revokedAt, forKey: .revokedAt)
            try c.encode(salt, forKey: .salt)
            try c.encode(hash, forKey: .hash)
            try c.encode(legacy, forKey: .legacy)
            try c.encode(lastUsedAt, forKey: .lastUsedAt)
            try c.encode(lastClient, forKey: .lastClient)
        }

        /// A record with a malformed salt or hash is dropped (it could never
        /// match), and unknown scopes are ignored.
        var key: APIKey? {
            guard let saltData = Data(base64Encoded: salt), saltData.count >= 16,
                  let hashData = Self.hexData(hash), hashData.count == 32 else { return nil }
            return APIKey(id: id, name: name, scopes: Array(Set(scopes.compactMap(APIScope.init(rawValue:)))).sorted(),
                          createdAt: createdAt, expiresAt: expiresAt, revokedAt: revokedAt,
                          salt: saltData, hash: hashData, legacy: legacy, ephemeral: false,
                          lastUsedAt: lastUsedAt, lastClient: lastClient)
        }

        private static func hexData(_ hex: String) -> Data? {
            let bytes = Array(hex.utf8)
            guard bytes.count % 2 == 0 else { return nil }
            var data = Data(capacity: bytes.count / 2)
            var index = 0
            while index < bytes.count {
                guard let byte = UInt8(String(decoding: bytes[index..<index + 2], as: UTF8.self), radix: 16) else {
                    return nil
                }
                data.append(byte)
                index += 2
            }
            return data
        }
    }
}

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// Named API keys: hashing at rest, the file's permissions, lifecycle (create,
/// revoke, rename, expiry), name rules, the one-time legacy token migration and
/// the launch override key. Every store lives in a temporary folder.
final class APIKeyStoreTests: XCTestCase {
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("api-keys.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vhk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A defaults instance that lives only in memory: a real suite leaves a
    /// plist behind in ~/Library/Preferences even after its domain is removed.
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.APIKeyStoreTests.memory") { InMemoryDefaults(name: $0) }
        defer { ThrowawayDefaults.remove(suite) }
        try body(defaults)
    }

    /// Writes an `api-keys.json` holding active `stt` keys with fixed ids, for
    /// tests that need an id `create` would only pick by chance. The hash is
    /// all zeros, so no real secret matches it.
    private func writeStoredKeys(_ keys: [(id: String, name: String)]) throws {
        let records: [[String: Any]] = keys.map { key in
            ["id": key.id, "name": key.name, "scopes": ["stt"], "created_at": "2026-01-01T00:00:00Z",
             "expires_at": NSNull(), "revoked_at": NSNull(),
             "salt": Data(repeating: 7, count: 16).base64EncodedString(),
             "hash": String(repeating: "0", count: 64), "legacy": false]
        }
        let file: [String: Any] = ["schema": 1, "keys": records]
        try JSONSerialization.data(withJSONObject: file).write(to: url)
    }

    // MARK: - Secrets and hashing

    func testSecretFormatAndOnlyAFingerprintReachesDisk() throws {
        let store = APIKeyStore(url: url)
        let (key, secret) = try store.create(name: "desk-pi", scopes: [.stt], expiresAt: nil)
        XCTAssertEqual(key.id.count, 8)
        XCTAssertTrue(key.id.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertTrue(secret.hasPrefix("vhk_\(key.id)_"))
        XCTAssertEqual(secret.count, 4 + 8 + 1 + 43)
        XCTAssertEqual(APIKeySecret.keyID(in: secret), key.id)
        XCTAssertNil(APIKeySecret.keyID(in: secret + "x"))
        XCTAssertNil(APIKeySecret.keyID(in: "vhk_ZZZZZZZZ_" + String(repeating: "a", count: 43)))

        let file = try String(contentsOf: url)
        XCTAssertFalse(file.contains(secret), "the secret must never be written")
        XCTAssertFalse(file.contains(String(secret.suffix(43))))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(file.utf8)) as? [String: Any])
        XCTAssertEqual(json["schema"] as? Int, 1)
        let record = try XCTUnwrap((json["keys"] as? [[String: Any]])?.first)
        XCTAssertEqual(record["name"] as? String, "desk-pi")
        XCTAssertEqual(record["scopes"] as? [String], ["stt"])
        XCTAssertEqual(record["legacy"] as? Bool, false)
        XCTAssertTrue(record["expires_at"] is NSNull)
        XCTAssertTrue(record["revoked_at"] is NSNull)
        // The stored hash is HMAC-SHA256(key: salt, data: full token).
        let salt = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(record["salt"] as? String)))
        XCTAssertGreaterThanOrEqual(salt.count, 16)
        let expected = HMAC<SHA256>.authenticationCode(for: Data(secret.utf8), using: SymmetricKey(data: salt))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(record["hash"] as? String, expected)
        XCTAssertTrue(key.matches(secret))
        XCTAssertFalse(key.matches(secret.dropLast() + (secret.hasSuffix("A") ? "B" : "A")))
    }

    func testFileIsPrivateAndReplacedAtomically() throws {
        let store = APIKeyStore(url: url)
        _ = try store.create(name: "one", scopes: [.stt], expiresAt: nil)
        _ = try store.create(name: "two", scopes: [.tts], expiresAt: nil)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers, ["api-keys.json"], "no temporary files may be left behind")
        // A loosened file is tightened again on load.
        chmod(url.path, 0o644)
        _ = APIKeyStore(url: url)
        let reloaded = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(reloaded?.intValue, 0o600)
    }

    func testKeysSurviveAReloadIncludingTombstones() throws {
        let store = APIKeyStore(url: url)
        let (kept, secret) = try store.create(name: "kept", scopes: [.stt, .tts], expiresAt: nil)
        let (gone, _) = try store.create(name: "gone", scopes: [.tts], expiresAt: nil)
        _ = try store.revoke("gone")
        let reloaded = APIKeyStore(url: url)
        let keys = reloaded.all()
        XCTAssertEqual(keys.map(\.name), ["kept", "gone"])
        XCTAssertEqual(keys.first?.scopes, [.stt, .tts])
        XCTAssertTrue(try XCTUnwrap(reloaded.key(matching: kept.id)).matches(secret))
        XCTAssertEqual(reloaded.key(matching: gone.id)?.status(at: Date()), .revoked)
    }

    func testUnreadableFileIsSetAsideNotOverwritten() throws {
        try Data("{ not json".utf8).write(to: url)
        let store = APIKeyStore(url: url)
        XCTAssertTrue(store.all().isEmpty)
        XCTAssertFalse(store.hasUsableRemoteKey())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".unreadable"))
    }

    func testFileFromANewerVersionIsNeverOverwritten() throws {
        let newer = Data(#"{"schema":2,"keys":[]}"#.utf8)
        try newer.write(to: url)
        let store = APIKeyStore(url: url)
        XCTAssertThrowsError(try store.create(name: "x", scopes: [.stt], expiresAt: nil))
        XCTAssertEqual(try Data(contentsOf: url), newer)
    }

    // MARK: - Lifecycle

    func testRevokeOneKeyLeavesTheOthersAndIsIdempotent() throws {
        let store = APIKeyStore(url: url)
        let (a, _) = try store.create(name: "a", scopes: [.stt], expiresAt: nil)
        let (b, _) = try store.create(name: "b", scopes: [.stt], expiresAt: nil)
        let revoked = try store.revoke("A")      // names match in any case
        XCTAssertEqual(revoked.id, a.id)
        XCTAssertNotNil(revoked.revokedAt)
        let again = try store.revoke(a.id)
        XCTAssertEqual(again.revokedAt, revoked.revokedAt)
        XCTAssertEqual(store.key(matching: b.id)?.status(at: Date()), .active)
        XCTAssertTrue(store.hasUsableRemoteKey())
        _ = try store.revoke(b.name)
        XCTAssertFalse(store.hasUsableRemoteKey())
        XCTAssertThrowsError(try store.revoke("nobody")) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .notFound("nobody"))
        }
    }

    func testRenameKeepsTheSecretAndEnforcesUniqueness() throws {
        let store = APIKeyStore(url: url)
        let (key, secret) = try store.create(name: "phone", scopes: [.tts], expiresAt: nil)
        _ = try store.create(name: "laptop", scopes: [.tts], expiresAt: nil)
        let renamed = try store.rename("phone", to: "pixel-8")
        XCTAssertEqual(renamed.id, key.id)
        XCTAssertEqual(renamed.name, "pixel-8")
        XCTAssertTrue(renamed.matches(secret))
        XCTAssertThrowsError(try store.rename("pixel-8", to: "LAPTOP")) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .duplicateName("LAPTOP"))
        }
        XCTAssertThrowsError(try store.rename("pixel-8", to: "has space"))
        // Renaming to its own name in another case is fine.
        XCTAssertEqual(try store.rename("pixel-8", to: "Pixel-8").name, "Pixel-8")
    }

    /// Integrator decision D6: a live key's name comes first, then an id, then
    /// a revoked key's name. A key named like another key's id, or "env" (the
    /// launch override's id), is the one `revoke` and `rename` act on; the
    /// other key is never touched.
    func testANameIsLookedUpBeforeAnIDSoOnlyTheNamedKeyChanges() throws {
        let store = APIKeyStore(url: url, environment: ["VOICEHUB_SERVER_TOKEN": "launch-secret"])
        let (laptop, _) = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        let (lookalike, _) = try store.create(name: laptop.id, scopes: [.tts], expiresAt: nil)
        let (userEnv, _) = try store.create(name: "env", scopes: [.stt], expiresAt: nil)
        func status(_ id: String) -> APIKeyStatus? { store.all().first { $0.id == id }?.status(at: Date()) }

        // "env" is the user's key, not the launch override.
        XCTAssertEqual(store.key(matching: " ENV ")?.id, userEnv.id)
        XCTAssertEqual(try store.revoke("env").id, userEnv.id)
        XCTAssertEqual(status(userEnv.id), .revoked)
        XCTAssertEqual(status(APIKeyStore.environmentKeyID), .active, "the launch override is untouched")
        // With no live key of that name left, the id comes before the tombstone.
        XCTAssertEqual(store.key(matching: "env")?.id, APIKeyStore.environmentKeyID)

        // A name equal to another key's id reaches the named key.
        XCTAssertEqual(store.key(matching: laptop.id)?.id, lookalike.id)
        XCTAssertEqual(try store.rename(laptop.id, to: "tablet").id, lookalike.id)
        XCTAssertEqual(store.key(matching: "laptop")?.id, laptop.id, "laptop keeps its name")
        // Nobody is named that any more: the id reaches its key, in any case.
        XCTAssertEqual(store.key(matching: laptop.id.uppercased())?.id, laptop.id)
        // A revoked key with that name never shadows the id.
        let (shadow, _) = try store.create(name: laptop.id, scopes: [.stt], expiresAt: nil)
        XCTAssertEqual(try store.revoke(laptop.id).id, shadow.id)
        XCTAssertEqual(status(laptop.id), .active)
        XCTAssertEqual(store.key(matching: laptop.id)?.id, laptop.id)
        // A revoked key is still found by its name when nothing else matches.
        XCTAssertEqual(try store.revoke("tablet").id, lookalike.id)
        XCTAssertEqual(store.key(matching: "tablet")?.id, lookalike.id)
        XCTAssertNil(store.key(matching: "   "))
        XCTAssertThrowsError(try store.revoke("")) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .notFound(""))
        }
    }

    /// Settings' Revoke button holds the key itself and revokes it by id. With
    /// names looked up first (D6), going through `revoke(<name|id>)` would
    /// revoke a different key named like that id, or the user's key named
    /// "env" instead of the launch override. `revoke(id:)` never does.
    func testRevokeByIDTouchesOnlyThatKeyEvenWhenAnotherKeyIsNamedLikeIt() throws {
        // A stored key with a fixed id that has letters, so its upper-case form
        // is always a different string. A random id can be all digits, and
        // upper-casing it changes nothing (#83), so the case check uses this one.
        let tabletID = "c0ffee42"
        try writeStoredKeys([(id: tabletID, name: "tablet")])
        let store = APIKeyStore(url: url, environment: ["VOICEHUB_SERVER_TOKEN": "launch-secret"])
        XCTAssertEqual(store.all().first?.id, tabletID, "the stored key loads")
        let (laptop, _) = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        let (lookalike, _) = try store.create(name: laptop.id, scopes: [.tts], expiresAt: nil)
        let (userEnv, _) = try store.create(name: "env", scopes: [.stt], expiresAt: nil)
        func status(_ id: String) -> APIKeyStatus? { store.all().first { $0.id == id }?.status(at: Date()) }

        XCTAssertEqual(try store.revoke(id: laptop.id).id, laptop.id)
        XCTAssertEqual(status(laptop.id), .revoked)
        XCTAssertEqual(status(lookalike.id), .active, "the key named like laptop's id is untouched")

        XCTAssertEqual(try store.revoke(id: APIKeyStore.environmentKeyID).id, APIKeyStore.environmentKeyID)
        XCTAssertEqual(status(APIKeyStore.environmentKeyID), .revoked)
        XCTAssertEqual(status(userEnv.id), .active, "the user's key named env is untouched")

        // Idempotent, exact (no case folding, no names), and unknown ids fail.
        XCTAssertEqual(try store.revoke(id: laptop.id).status(at: Date()), .revoked)
        for missing in [tabletID.uppercased(), "laptop", "tablet", "nobody"] {
            XCTAssertThrowsError(try store.revoke(id: missing), missing) { error in
                XCTAssertEqual(error as? APIKeyStoreError, .notFound(missing))
            }
        }
        XCTAssertEqual(status(tabletID), .active, "an id in another case revokes nothing")
        // The persisted revocation reaches disk; the override stays in memory.
        let reloaded = APIKeyStore(url: url)
        XCTAssertEqual(reloaded.all().first { $0.id == tabletID }?.status(at: Date()), .active)
        XCTAssertEqual(reloaded.all().first { $0.id == laptop.id }?.status(at: Date()), .revoked)
        XCTAssertEqual(reloaded.all().first { $0.id == lookalike.id }?.status(at: Date()), .active)
        XCTAssertEqual(reloaded.all().first { $0.id == userEnv.id }?.status(at: Date()), .active)
    }

    /// The Settings row revokes the key it shows, by id (see the test above).
    func testSettingsRevokesTheKeyItShowsByID() throws {
        let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: packageRoot.appendingPathComponent("Sources/VoiceCore/SettingsSection.swift"))
        XCTAssertTrue(source.contains("appState.revokeAPIKey(id: key.id)"))
        XCTAssertFalse(source.contains("appState.revokeAPIKey(key."), "Settings must not revoke through a name lookup")
    }

    func testExpiryAndStatus() throws {
        let now = Date()
        let store = APIKeyStore(url: url)
        let (key, _) = try store.create(name: "short", scopes: [.stt], expiresAt: now.addingTimeInterval(60), now: now)
        XCTAssertEqual(key.status(at: now), .active)
        XCTAssertTrue(key.isUsable(at: now))
        XCTAssertEqual(key.status(at: now.addingTimeInterval(61)), .expired)
        XCTAssertFalse(key.isUsable(at: now.addingTimeInterval(61)))
        XCTAssertFalse(store.hasUsableRemoteKey(now: now.addingTimeInterval(61)))
        XCTAssertThrowsError(try store.create(name: "late", scopes: [.stt], expiresAt: now, now: now)) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .expiryInPast)
        }
        // Revoked wins over expired.
        _ = try store.revoke("short")
        XCTAssertEqual(store.key(matching: "short")?.status(at: now.addingTimeInterval(61)), .revoked)
    }

    func testNameRules() throws {
        let store = APIKeyStore(url: url)
        for bad in ["", "   ", String(repeating: "a", count: 65), "has space", "slash/name", "émoji", "a+b"] {
            XCTAssertThrowsError(try store.create(name: bad, scopes: [.stt], expiresAt: nil), bad)
        }
        XCTAssertEqual(try store.create(name: String(repeating: "a", count: 64), scopes: [.stt], expiresAt: nil).key.name.count, 64)
        XCTAssertEqual(try store.create(name: " A.b_c-1 ", scopes: [.stt], expiresAt: nil).key.name, "A.b_c-1")
        XCTAssertThrowsError(try store.create(name: "a.B_c-1", scopes: [.tts], expiresAt: nil)) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .duplicateName("a.B_c-1"))
        }
        // A revoked key's name can be reused.
        _ = try store.revoke("A.b_c-1")
        XCTAssertNoThrow(try store.create(name: "a.b_c-1", scopes: [.tts], expiresAt: nil))
        XCTAssertEqual(store.key(matching: "A.B_C-1")?.revokedAt, nil, "the live key wins over the tombstone")
        XCTAssertThrowsError(try store.create(name: "none", scopes: [], expiresAt: nil)) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .invalidScopes)
        }
    }

    func testLastUseIsKeptInMemoryAndFlushedWithoutTheSecret() throws {
        let store = APIKeyStore(url: url)
        let (key, secret) = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        let before = store.revision
        store.recordUse(id: key.id, client: .tailscale)
        XCTAssertGreaterThan(store.revision, before)
        XCTAssertEqual(store.key(matching: "pi")?.lastClient, "tailscale")
        XCTAssertNotNil(store.key(matching: "pi")?.lastUsedAt)
        // The last save was just now, so nothing is due yet...
        store.flushIfDue()
        XCTAssertFalse(try String(contentsOf: url).contains("tailscale"))
        // ...but quitting writes it.
        store.flush()
        let file = try String(contentsOf: url)
        XCTAssertTrue(file.contains("\"last_client\" : \"tailscale\""))
        XCTAssertFalse(file.contains(secret))
        XCTAssertEqual(APIKeyStore(url: url).key(matching: "pi")?.lastClient, "tailscale")
        // A minute later the periodic check writes pending details on its own.
        store.recordUse(id: key.id, client: .lan)
        store.flushIfDue(now: Date().addingTimeInterval(APIKeyStore.flushInterval + 1))
        store.flush()   // wait for the background write
        XCTAssertTrue(try String(contentsOf: url).contains("\"last_client\" : \"lan\""))
    }

    // MARK: - Legacy token migration

    func testLegacyTokenIsImportedOnceAndStillWorks() throws {
        try withDefaults { defaults in
            defaults.set("  old-shared-token \n", forKey: "server.token")
            let store = APIKeyStore(url: url)
            XCTAssertTrue(store.migrateLegacyToken(defaults: defaults))
            let legacy = try XCTUnwrap(store.key(matching: APIKeyStore.legacyKeyName))
            XCTAssertTrue(legacy.legacy)
            XCTAssertEqual(legacy.scopes, [.stt, .tts])
            XCTAssertTrue(legacy.matches("old-shared-token"))
            XCTAssertTrue(legacy.isCandidate(for: "old-shared-token"))
            XCTAssertNil(defaults.string(forKey: "server.token"))
            XCTAssertTrue(defaults.bool(forKey: "server.requireKeyLocal"))
            XCTAssertTrue(defaults.bool(forKey: "server.legacyTokenMigrated"))
            XCTAssertFalse(try String(contentsOf: url).contains("old-shared-token"))
            // The old token keeps working from this Mac and from elsewhere.
            for peer in [ClientNetworkKind.loopback, .lan, .tailscale] {
                XCTAssertEqual(APIAuthorizer.decide(path: "/tts", presentedToken: "old-shared-token", peer: peer,
                                                    requireLocalKey: true, keys: store.all(), now: Date()),
                               .allow(legacy.caller))
            }
            // Only once: a token that reappears later is not imported again.
            defaults.set("another", forKey: "server.token")
            XCTAssertFalse(store.migrateLegacyToken(defaults: defaults))
            XCTAssertEqual(store.all().filter(\.legacy).count, 1)
        }
    }

    func testNoLegacyTokenMeansNothingToMigrate() throws {
        try withDefaults { defaults in
            let store = APIKeyStore(url: url)
            XCTAssertFalse(store.migrateLegacyToken(defaults: defaults))
            XCTAssertTrue(store.all().isEmpty)
            XCTAssertFalse(defaults.bool(forKey: "server.requireKeyLocal"))
            XCTAssertTrue(defaults.bool(forKey: "server.legacyTokenMigrated"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            defaults.set("late-token", forKey: "server.token")
            XCTAssertFalse(store.migrateLegacyToken(defaults: defaults))
            XCTAssertTrue(store.all().isEmpty)
        }
    }

    /// A token that cannot be imported yet (here: the key file belongs to a
    /// newer Voice Hub) stays for the next launch, and keyless callers stay
    /// refused on this Mac as they were while the token was set.
    func testFailedLegacyImportKeepsRequiringAKey() throws {
        try withDefaults { defaults in
            try Data(#"{"schema":2,"keys":[]}"#.utf8).write(to: url)
            defaults.set("old-shared-token", forKey: "server.token")
            let store = APIKeyStore(url: url)
            XCTAssertFalse(store.migrateLegacyToken(defaults: defaults))
            XCTAssertEqual(defaults.string(forKey: "server.token"), "old-shared-token", "kept for the next launch")
            XCTAssertFalse(defaults.bool(forKey: "server.legacyTokenMigrated"))
            XCTAssertTrue(defaults.bool(forKey: "server.requireKeyLocal"))
            XCTAssertEqual(APIAuthorizer.decide(path: "/stt", presentedToken: nil, peer: .loopback,
                                                requireLocalKey: defaults.bool(forKey: "server.requireKeyLocal"),
                                                keys: store.all(), now: Date()),
                           .deny(status: 401, reason: .missingKey, requiredScope: nil))
        }
    }

    func testBlankLegacyTokenIsNotImported() throws {
        try withDefaults { defaults in
            defaults.set("   ", forKey: "server.token")
            let store = APIKeyStore(url: url)
            XCTAssertFalse(store.migrateLegacyToken(defaults: defaults))
            XCTAssertTrue(store.all().isEmpty)
            XCTAssertFalse(defaults.bool(forKey: "server.requireKeyLocal"))
        }
    }

    // MARK: - Launch override

    func testEnvironmentTokenIsAnEphemeralKey() throws {
        let store = APIKeyStore(url: url, environment: ["VOICEHUB_SERVER_TOKEN": " launch-secret "])
        let key = try XCTUnwrap(store.all().first)
        XCTAssertEqual(key.id, "env")
        XCTAssertEqual(key.name, "env-override")
        XCTAssertEqual(key.scopes, [.stt, .tts])
        XCTAssertTrue(key.ephemeral)
        XCTAssertTrue(key.matches("launch-secret"))
        XCTAssertTrue(store.hasUsableRemoteKey())
        // Never persisted, even after another key is saved.
        _ = try store.create(name: "saved", scopes: [.stt], expiresAt: nil)
        XCTAssertFalse(try String(contentsOf: url).contains("env-override"))
        XCTAssertEqual(APIKeyStore(url: url).all().map(\.name), ["saved"])
        // It cannot be renamed, and its name is taken while it lives.
        XCTAssertThrowsError(try store.rename("env-override", to: "x"))
        XCTAssertThrowsError(try store.create(name: "ENV-OVERRIDE", scopes: [.stt], expiresAt: nil))
        // Revoking it lasts for this launch.
        XCTAssertEqual(try store.revoke("env").status(at: Date()), .revoked)
        store.recordUse(id: "env", client: .loopback)
        XCTAssertNil(APIKeyStore(url: url).key(matching: "env"))
        XCTAssertTrue(APIKeyStore(url: url, environment: [:]).all().allSatisfy { !$0.ephemeral })
    }

    // MARK: - Control results

    func testKeyInfoNeverCarriesSecretMaterial() throws {
        let store = APIKeyStore(url: url)
        let (key, secret) = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        let info = KeysControlCommands.keyInfo(key, now: Date())
        XCTAssertEqual(Set(info.objectValue?.keys.map { $0 } ?? []), [
            "id", "name", "scopes", "created_at", "expires_at", "revoked_at", "last_used_at",
            "last_client", "status", "legacy", "ephemeral"])
        XCTAssertEqual(info["status"], "active")
        XCTAssertEqual(info["scopes"], ["stt"])
        XCTAssertEqual(info["expires_at"], .null)
        let text = KeysControlCommands.listResult(store.all(), now: Date()).encodedString()
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains(key.salt.base64EncodedString()))
    }

    func testCreateArgumentsAreValidated() throws {
        let now = Date()
        let parsed = try KeysControlCommands.parseCreate(
            ["name": "phone", "scopes": ["tts", "stt", "tts"], "expires_at": "2099-01-31T00:00:00Z"], now: now)
        XCTAssertEqual(parsed.scopes, [.stt, .tts])
        XCTAssertEqual(parsed.expiresAt, ControlTime.date("2099-01-31T00:00:00Z"))
        XCTAssertEqual(try KeysControlCommands.parseCreate(["name": "a"], now: now).scopes, [.stt, .tts])
        XCTAssertEqual(try KeysControlCommands.parseCreate(["name": "a", "scopes": "stt"], now: now).scopes, [.stt])
        let invalid: [JSONValue] = [
            ["scopes": ["stt"]],
            ["name": "bad name"],
            ["name": "a", "scopes": []],
            ["name": "a", "scopes": ["admin"]],
            ["name": "a", "scopes": [1]],
            ["name": "a", "expires_at": "tomorrow"],
            ["name": "a", "expires_at": "2001-01-01T00:00:00Z"],
            ["name": "a", "expires_at": 5],
        ]
        for args in invalid {
            XCTAssertThrowsError(try KeysControlCommands.parseCreate(args, now: now), args.encodedString()) { error in
                XCTAssertEqual((error as? ControlError)?.code, .invalidArgument)
            }
        }
        XCTAssertEqual(KeysControlCommands.controlError(APIKeyStoreError.notFound("x")).code, .notFound)
        XCTAssertEqual(KeysControlCommands.controlError(APIKeyStoreError.duplicateName("x")).code, .invalidArgument)
        XCTAssertEqual(KeysControlCommands.controlError(APIKeyStoreError.saveFailed("disk")).code, .failed)
    }

    func testRevokeRequiresConfirmationBeforeTouchingTheApp() {
        let recorder = ControlReplyRecorder()
        let request = ControlRequest(cmd: "keys.revoke", args: ["key": "pi"])
        AppControlRouter.dispatch(ControlIncoming(request: request, body: Data(), peerUID: getuid()),
                                  reply: recorder.replier(), appState: nil)
        XCTAssertTrue(recorder.wait())
        XCTAssertEqual(recorder.result?.error?.code, .confirmationRequired)
        let limitRecorder = ControlReplyRecorder()
        let limitRequest = ControlRequest(cmd: "network.access_log", args: ["limit": 0])
        AppControlRouter.dispatch(ControlIncoming(request: limitRequest, body: Data(), peerUID: getuid()),
                                  reply: limitRecorder.replier(), appState: nil)
        XCTAssertTrue(limitRecorder.wait())
        XCTAssertEqual(limitRecorder.result?.error?.code, .invalidArgument)
        XCTAssertEqual(try KeysControlCommands.accessLogLimit([:]).get(), 50)
        XCTAssertEqual(try KeysControlCommands.accessLogLimit(["limit": 5000]).get(), ServerAccessLog.maximumEntries)
    }
}

/// The calls the legacy migration makes, kept in memory; nothing reaches cfprefsd.
private final class InMemoryDefaults: ThrowawayDefaults.Suite {
    private var values: [String: Any] = [:]

    init?(name: String) { super.init(suiteName: name) }

    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
}

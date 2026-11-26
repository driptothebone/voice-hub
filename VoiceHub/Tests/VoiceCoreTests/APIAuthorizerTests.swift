import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// The pure authorization decision (spec §4 with integrator decision D1):
/// every route class against no key, a wrong / expired / revoked / valid /
/// wrong-scope key, from loopback, Local network and Tailscale, with "Require
/// a key from this Mac too" on and off. Also the refusal bodies, access-log
/// values and job visibility.
final class APIAuthorizerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func key(_ id: String, _ name: String, _ scopes: [APIScope], secret: String,
                     expires: Date? = nil, revoked: Date? = nil) -> APIKey {
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        return APIKey(id: id, name: name, scopes: scopes, createdAt: now.addingTimeInterval(-86_400),
                      expiresAt: expires, revokedAt: revoked, salt: salt,
                      hash: APIKeySecret.digest(of: secret, salt: salt))
    }

    private func secret(_ id: String) -> String {
        "vhk_\(id)_" + String(repeating: "A", count: 42) + String(id.last!)
    }

    private lazy var sttKey = key("00000001", "stt-only", [.stt], secret: secret("00000001"))
    private lazy var ttsKey = key("00000002", "tts-only", [.tts], secret: secret("00000002"))
    private lazy var bothKey = key("00000003", "both", [.stt, .tts], secret: secret("00000003"))
    private lazy var expiredKey = key("00000004", "old", [.stt, .tts], secret: secret("00000004"),
                                      expires: now.addingTimeInterval(-1))
    private lazy var revokedKey = key("00000005", "gone", [.stt, .tts], secret: secret("00000005"),
                                      revoked: now.addingTimeInterval(-60))
    private var keys: [APIKey] { [sttKey, ttsKey, bothKey, expiredKey, revokedKey] }

    private func decide(_ path: String, _ token: String?, _ peer: ClientNetworkKind,
                        requireLocal: Bool = false) -> APIAuthDecision {
        APIAuthorizer.decide(path: path, presentedToken: token, peer: peer,
                             requireLocalKey: requireLocal, keys: keys, now: now)
    }

    private let routes: [(path: String, access: APIRouteAccess)] = [
        ("/health", .open),
        ("/stt", .scope(.stt)), ("/v1/audio/transcriptions", .scope(.stt)),
        ("/tts", .scope(.tts)), ("/v1/audio/speech", .scope(.tts)), ("/voices", .scope(.tts)),
        ("/v1/audio/voices", .scope(.tts)), ("/v1/audio/models", .scope(.tts)),
        ("/v1/models", .anyKey), ("/jobs", .anyKey), ("/jobs/abc", .anyKey), ("/jobs/abc/result", .anyKey),
        ("/unknown", .anyKey),
    ]

    func testRouteScopeTable() {
        for route in routes {
            XCTAssertEqual(APIAuthorizer.access(for: route.path), route.access, route.path)
        }
    }

    func testFullDecisionMatrix() {
        let peers: [ClientNetworkKind] = [.loopback, .lan, .tailscale]
        for route in routes {
            for peer in peers {
                for requireLocal in [false, true] {
                    let label = "\(route.path) \(peer) requireLocal=\(requireLocal)"
                    let d = { (token: String?) in self.decide(route.path, token, peer, requireLocal: requireLocal) }
                    if route.access == .open {
                        // /health is open to every admitted peer, key or not.
                        for token in [nil, "wrong", secret("00000004"), secret("00000005")] {
                            XCTAssertEqual(d(token), .allow(.local), label)
                        }
                        continue
                    }
                    if peer == .loopback && !requireLocal {
                        // This Mac with the option off: every request is let in
                        // as .local. A key never refuses it and never changes
                        // what it may do, valid or not, with the scope or not.
                        for token in [nil, "", "wrong", secret("00000009"), secret("00000004"), secret("00000005"),
                                      secret("00000001"), secret("00000002"), secret("00000003")] {
                            XCTAssertEqual(d(token), .allow(.local), "\(label) token=\(token ?? "none")")
                        }
                        continue
                    }
                    // Anywhere else, no key is refused...
                    let missing = APIAuthDecision.deny(status: 401, reason: .missingKey, requiredScope: nil)
                    XCTAssertEqual(d(nil), missing, label)
                    XCTAssertEqual(d(""), missing, label)
                    // ...and a presented key is checked.
                    XCTAssertEqual(d("wrong"), .deny(status: 401, reason: .invalidKey, requiredScope: nil), label)
                    XCTAssertEqual(d(secret("00000009")), .deny(status: 401, reason: .invalidKey, requiredScope: nil), label)
                    XCTAssertEqual(d(secret("00000004")), .deny(status: 401, reason: .expiredKey, requiredScope: nil), label)
                    XCTAssertEqual(d(secret("00000005")), .deny(status: 401, reason: .revokedKey, requiredScope: nil), label)
                    XCTAssertEqual(d(secret("00000003")), .allow(bothKey.caller), label)
                    switch route.access {
                    case .scope(.stt):
                        XCTAssertEqual(d(secret("00000001")), .allow(sttKey.caller), label)
                        XCTAssertEqual(d(secret("00000002")), .deny(status: 403, reason: .missingScope, requiredScope: .stt), label)
                    case .scope(.tts):
                        XCTAssertEqual(d(secret("00000002")), .allow(ttsKey.caller), label)
                        XCTAssertEqual(d(secret("00000001")), .deny(status: 403, reason: .missingScope, requiredScope: .tts), label)
                    default:
                        XCTAssertEqual(d(secret("00000001")), .allow(sttKey.caller), label)
                        XCTAssertEqual(d(secret("00000002")), .allow(ttsKey.caller), label)
                    }
                }
            }
        }
    }

    func testExpiredOrRevokedOnlyWhenTheSecretMatches() {
        // Right id, wrong secret: invalid, not "revoked" (that would confirm the id).
        let wrongSecret = "vhk_00000005_" + String(repeating: "B", count: 43)
        XCTAssertEqual(decide("/stt", wrongSecret, .lan), .deny(status: 401, reason: .invalidKey, requiredScope: nil))
        let wrongExpired = "vhk_00000004_" + String(repeating: "B", count: 43)
        XCTAssertEqual(decide("/stt", wrongExpired, .lan), .deny(status: 401, reason: .invalidKey, requiredScope: nil))
    }

    func testLegacyAndLaunchKeysMatchWithoutTheVhkShape() {
        let salt = Data(repeating: 3, count: 16)
        let legacy = APIKey(id: "0000000a", name: "legacy-shared-token", scopes: [.stt, .tts], createdAt: now,
                            expiresAt: nil, revokedAt: nil, salt: salt,
                            hash: APIKeySecret.digest(of: "plain old token", salt: salt), legacy: true)
        XCTAssertEqual(APIAuthorizer.decide(path: "/stt", presentedToken: "plain old token", peer: .loopback,
                                            requireLocalKey: true, keys: [sttKey, legacy], now: now),
                       .allow(legacy.caller))
        // A non-legacy key never matches a token that names another id.
        XCTAssertFalse(sttKey.isCandidate(for: secret("00000002")))
        XCTAssertTrue(sttKey.isCandidate(for: secret("00000001")))
    }

    /// The old token was accepted in either header, so a placeholder Bearer
    /// (OpenAI libraries always send one) must not hide a real key sent in
    /// `X-Voice-Hub-Token`. Refusals of a key that matched name it.
    func testEitherHeaderMayCarryTheKey() {
        func evaluate(_ headers: [String: String], peer: ClientNetworkKind = .lan) -> (decision: APIAuthDecision, keyName: String?) {
            APIAuthorizer.evaluate(path: "/stt", headers: headers, peer: peer, requireLocalKey: false,
                                   keys: keys, now: now)
        }
        let both = evaluate(["authorization": "Bearer sk-placeholder", "x-voice-hub-token": secret("00000001")])
        XCTAssertEqual(both.decision, .allow(sttKey.caller))
        XCTAssertEqual(both.keyName, "stt-only")
        XCTAssertEqual(evaluate(["authorization": "Bearer \(secret("00000001"))", "x-voice-hub-token": "junk"]).decision,
                       .allow(sttKey.caller))
        // Nothing valid: a matched key's refusal says more than invalid_key.
        let revoked = evaluate(["authorization": "Bearer junk", "x-voice-hub-token": secret("00000005")])
        XCTAssertEqual(revoked.decision, .deny(status: 401, reason: .revokedKey, requiredScope: nil))
        XCTAssertEqual(revoked.keyName, "gone")
        let scope = evaluate(["authorization": "Bearer \(secret("00000002"))"])
        XCTAssertEqual(scope.decision, .deny(status: 403, reason: .missingScope, requiredScope: .stt))
        XCTAssertEqual(scope.keyName, "tts-only")
        let expired = evaluate(["x-voice-hub-token": secret("00000004")])
        XCTAssertEqual(expired.decision, .deny(status: 401, reason: .expiredKey, requiredScope: nil))
        XCTAssertEqual(expired.keyName, "old")
        let invalid = evaluate(["authorization": "Bearer junk", "x-voice-hub-token": "other junk"])
        XCTAssertEqual(invalid.decision, .deny(status: 401, reason: .invalidKey, requiredScope: nil))
        XCTAssertNil(invalid.keyName)
        // On this Mac with "Require a key" off, a placeholder (OpenAI libraries
        // always send one) cannot refuse a request that needs no key...
        XCTAssertEqual(evaluate(["authorization": "Bearer sk-placeholder"], peer: .loopback).decision, .allow(.local))
        XCTAssertNil(evaluate(["authorization": "Bearer sk-placeholder"], peer: .loopback).keyName)
        // ...and a real key does not change the caller (still .local), but the
        // access log still names it, even after a placeholder...
        let labelled = evaluate(["authorization": "Bearer sk-placeholder", "x-voice-hub-token": secret("00000001")], peer: .loopback)
        XCTAssertEqual(labelled.decision, .allow(.local))
        XCTAssertEqual(labelled.keyName, "stt-only")
        // ...also when the key lacks the route's scope. Revoked and expired
        // keys are not named: they no longer identify anyone.
        let unscoped = evaluate(["authorization": "Bearer \(secret("00000002"))"], peer: .loopback)
        XCTAssertEqual(unscoped.decision, .allow(.local))
        XCTAssertEqual(unscoped.keyName, "tts-only")
        for gone in [secret("00000004"), secret("00000005")] {
            let outcome = evaluate(["authorization": "Bearer \(gone)"], peer: .loopback)
            XCTAssertEqual(outcome.decision, .allow(.local))
            XCTAssertNil(outcome.keyName)
        }
        // /health names no key, from anywhere.
        XCTAssertNil(APIAuthorizer.evaluate(path: "/health", headers: ["authorization": "Bearer \(secret("00000001"))"],
                                            peer: .loopback, requireLocalKey: false, keys: keys, now: now).keyName)
        // With the option on, the placeholder is checked like anywhere else.
        XCTAssertEqual(APIAuthorizer.evaluate(path: "/stt", headers: ["authorization": "Bearer sk-placeholder"], peer: .loopback,
                                              requireLocalKey: true, keys: keys, now: now).decision,
                       .deny(status: 401, reason: .invalidKey, requiredScope: nil))
        // No key: unchanged.
        XCTAssertEqual(evaluate([:], peer: .loopback).decision, .allow(.local))
        XCTAssertNil(evaluate([:], peer: .loopback).keyName)
        XCTAssertEqual(evaluate([:]).decision, .deny(status: 401, reason: .missingKey, requiredScope: nil))
        // The same token in both headers counts once; Bearer comes first.
        XCTAssertEqual(APIAuthorizer.presentedTokens(headers: ["authorization": "Bearer abc", "x-voice-hub-token": "abc"]),
                       ["abc"])
        XCTAssertEqual(APIAuthorizer.presentedTokens(headers: ["authorization": "Bearer a", "x-voice-hub-token": "b"]),
                       ["a", "b"])
        XCTAssertEqual(APIAuthorizer.presentedToken(headers: ["authorization": "Bearer a", "x-voice-hub-token": "b"]), "a")
    }

    /// The launch override set to the old token after its imported key was
    /// revoked: the key that still works is the one that matches.
    func testAWorkingKeyWinsWhenTwoShareASecret() {
        let salt = Data(repeating: 9, count: 16)
        let hash = APIKeySecret.digest(of: "shared secret", salt: salt)
        let legacy = APIKey(id: "0000000b", name: "legacy-shared-token", scopes: [.stt, .tts], createdAt: now,
                            expiresAt: nil, revokedAt: now, salt: salt, hash: hash, legacy: true)
        let launch = APIKey(id: "env", name: "env-override", scopes: [.stt, .tts], createdAt: now,
                            expiresAt: nil, revokedAt: nil, salt: salt, hash: hash, ephemeral: true)
        XCTAssertEqual(APIAuthorizer.decide(path: "/stt", presentedToken: "shared secret", peer: .lan,
                                            requireLocalKey: false, keys: [legacy, launch], now: now),
                       .allow(launch.caller))
        XCTAssertEqual(APIAuthorizer.decide(path: "/stt", presentedToken: "shared secret", peer: .lan,
                                            requireLocalKey: false, keys: [legacy], now: now),
                       .deny(status: 401, reason: .revokedKey, requiredScope: nil))
    }

    func testRefusalBodies() throws {
        let missing = try XCTUnwrap(APIAuthorizer.response(
            for: .deny(status: 401, reason: .missingKey, requiredScope: nil), path: "/stt"))
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: missing.body) as? [String: String],
                       ["error": "unauthorized", "reason": "missing_key"])
        let scope = try XCTUnwrap(APIAuthorizer.response(
            for: .deny(status: 403, reason: .missingScope, requiredScope: .stt), path: "/stt"))
        XCTAssertEqual(scope.status, 403)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: scope.body) as? [String: String],
                       ["error": "forbidden", "reason": "missing_scope", "required_scope": "stt"])
        // OpenAI routes keep the OpenAI error shape, with the reason as `code`.
        let openAI = try XCTUnwrap(APIAuthorizer.response(
            for: .deny(status: 401, reason: .revokedKey, requiredScope: nil), path: "/v1/audio/speech"))
        let error = try XCTUnwrap((try JSONSerialization.jsonObject(with: openAI.body) as? [String: Any])?["error"]
                                  as? [String: String])
        XCTAssertEqual(error["code"], "revoked_key")
        XCTAssertEqual(error["type"], "invalid_request_error")
        XCTAssertEqual(error["message"], "unauthorized")
        let openAIScope = try XCTUnwrap(APIAuthorizer.response(
            for: .deny(status: 403, reason: .missingScope, requiredScope: .tts), path: "/v1/audio/speech"))
        XCTAssertEqual(openAIScope.status, 403)
        XCTAssertNil(APIAuthorizer.response(for: .allow(.local), path: "/stt"))
    }

    func testAccessLogValues() {
        XCTAssertEqual(APIAuthorizer.accessLogAuth(for: .allow(.local), path: "/health"), "open")
        XCTAssertEqual(APIAuthorizer.accessLogAuth(for: .allow(.local), path: "/stt"), "local")
        XCTAssertEqual(APIAuthorizer.accessLogAuth(for: .allow(.control), path: "/stt"), "control")
        XCTAssertEqual(APIAuthorizer.accessLogAuth(for: .allow(bothKey.caller), path: "/stt"), "key")
        for reason in [APIAuthReason.missingKey, .invalidKey, .expiredKey, .revokedKey, .missingScope] {
            let auth = APIAuthorizer.accessLogAuth(for: .deny(status: 401, reason: reason, requiredScope: nil), path: "/stt")
            XCTAssertEqual(auth, reason.rawValue)
            XCTAssertTrue(ServerAccessEntry.authValues.contains(auth))
        }
    }

    func testJobVisibility() {
        XCTAssertTrue(APIAuthorizer.canAccessJob(caller: .local, kind: .stt, owner: nil))
        XCTAssertTrue(APIAuthorizer.canAccessJob(caller: .local, kind: .tts, owner: "00000001"))
        XCTAssertTrue(APIAuthorizer.canAccessJob(caller: .control, kind: .stt, owner: "00000001"))
        XCTAssertTrue(APIAuthorizer.canAccessJob(caller: sttKey.caller, kind: .stt, owner: sttKey.id))
        XCTAssertFalse(APIAuthorizer.canAccessJob(caller: sttKey.caller, kind: .stt, owner: bothKey.id), "another key's job")
        XCTAssertFalse(APIAuthorizer.canAccessJob(caller: sttKey.caller, kind: .stt, owner: nil), "a keyless job")
        XCTAssertFalse(APIAuthorizer.canAccessJob(caller: sttKey.caller, kind: .tts, owner: sttKey.id), "kind outside scope")
        XCTAssertTrue(APIAuthorizer.canAccessJob(caller: bothKey.caller, kind: .tts, owner: bothKey.id))
    }

    func testJobQueryAnswersUnknownForOtherKeysJobs() throws {
        let manager = JobManager(caps: [.whisper: 1, .kokoro: 1])
        let done = expectation(description: "done")
        let job = try XCTUnwrap(manager.submit(kind: .stt, engine: .whisper, owner: sttKey.id,
                                               work: { JobOutcome(text: "hello") },
                                               onComplete: { _ in done.fulfill() }))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(manager.snapshot(id: job.id)?.owner, sttKey.id)
        func status(_ caller: APICaller, _ suffix: String = "") -> Int {
            VoiceAppState.jobQueryResponse(path: "/jobs/\(job.id)\(suffix)", caller: caller, jobs: manager).status
        }
        XCTAssertEqual(status(sttKey.caller), 200)
        XCTAssertEqual(status(sttKey.caller, "/result"), 200)
        XCTAssertEqual(status(bothKey.caller), 404)
        XCTAssertEqual(status(bothKey.caller, "/result"), 404)
        XCTAssertEqual(status(ttsKey.caller), 404)
        XCTAssertEqual(status(.local), 200)
        let unknown = VoiceAppState.jobQueryResponse(path: "/jobs/\(job.id)", caller: bothKey.caller, jobs: manager)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: unknown.body) as? [String: String],
                       ["error": "unknown job", "state": "unknown"])
        XCTAssertEqual(VoiceAppState.jobQueryResponse(path: "/jobs/nope", caller: .local, jobs: manager).status, 404)
    }

    /// The same headers decide the submit and the poll the same way. On this
    /// Mac with "Require a key" off a key without the route's scope used to be
    /// .local when submitting (no owner) but a key caller when polling, so it
    /// got 404 for its own job; now both are .local and the poll answers.
    func testSameMacKeyWithoutTheScopeCanPollItsOwnJob() throws {
        let headers = ["authorization": "Bearer \(secret("00000002"))"]   // tts-only, polling an stt job
        func outcome(_ path: String, peer: ClientNetworkKind = .loopback,
                     requireLocal: Bool = false) -> (decision: APIAuthDecision, keyName: String?) {
            APIAuthorizer.evaluate(path: path, headers: headers, peer: peer, requireLocalKey: requireLocal,
                                   keys: keys, now: now)
        }
        guard case .allow(let submitter) = outcome("/stt").decision else { return XCTFail("submit refused") }
        XCTAssertEqual(submitter, .local)
        let manager = JobManager(caps: [.whisper: 1, .kokoro: 1])
        let done = expectation(description: "done")
        let job = try XCTUnwrap(manager.submit(kind: .stt, engine: .whisper, owner: submitter.keyID,
                                               work: { JobOutcome(text: "hello") },
                                               onComplete: { _ in done.fulfill() }))
        wait(for: [done], timeout: 2)
        XCTAssertNil(manager.snapshot(id: job.id)?.owner, "a same-Mac job has no owner")
        for suffix in ["", "/result"] {
            let poll = outcome("/jobs/\(job.id)\(suffix)")
            guard case .allow(let poller) = poll.decision else { return XCTFail("poll refused") }
            XCTAssertEqual(poller, .local)
            XCTAssertEqual(poll.keyName, "tts-only")
            XCTAssertEqual(VoiceAppState.jobQueryResponse(path: "/jobs/\(job.id)\(suffix)", caller: poller,
                                                          jobs: manager).status, 200)
        }
        // Another device, or this Mac with the option on: the strict rules.
        for (peer, requireLocal) in [(ClientNetworkKind.lan, false), (.tailscale, false), (.loopback, true)] {
            XCTAssertEqual(outcome("/stt", peer: peer, requireLocal: requireLocal).decision,
                           .deny(status: 403, reason: .missingScope, requiredScope: .stt))
            XCTAssertEqual(outcome("/stt", peer: peer, requireLocal: requireLocal).keyName, "tts-only")
            guard case .allow(let poller) = outcome("/jobs/\(job.id)", peer: peer, requireLocal: requireLocal).decision
            else { return XCTFail("poll refused") }
            XCTAssertEqual(poller, ttsKey.caller)
            XCTAssertEqual(VoiceAppState.jobQueryResponse(path: "/jobs/\(job.id)", caller: poller, jobs: manager).status,
                           404, "a key sees only its own jobs of its own kind")
        }
    }

    func testEffectiveScopeOpensOnlyWithAUsableKey() {
        XCTAssertEqual(ServerBindScope.network.effective(hasUsableRemoteKey: false), .loopback)
        XCTAssertEqual(ServerBindScope.lanOnly.effective(hasUsableRemoteKey: true), .lanOnly)
        XCTAssertFalse(ServerAuthContext.localOnly.hasUsableRemoteKey())
        XCTAssertEqual(ServerAuthContext.localOnly.decide("/stt", [:], .loopback), .allow(.local))
        XCTAssertEqual(ServerAuthContext.localOnly.decide("/stt", [:], .lan),
                       .deny(status: 401, reason: .missingKey, requiredScope: nil))
    }
}

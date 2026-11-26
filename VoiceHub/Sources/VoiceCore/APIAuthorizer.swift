import Foundation

/// What a route needs from the caller.
enum APIRouteAccess: Equatable {
    /// `/health`: open to every admitted peer, even with "Require a key from
    /// this Mac too" on.
    case open
    /// A key with this scope (or a keyless same-Mac caller).
    case scope(APIScope)
    /// Any valid key (job polling, model lists, unknown paths).
    case anyKey
}

/// The HTTP API's authorization decision (spec §4). Pure: the listener calls
/// it with the request headers before reading the body, so a refused upload
/// never reaches memory.
enum APIAuthorizer {
    static func access(for path: String) -> APIRouteAccess {
        switch path {
        case "/health": return .open
        // #96: a device with no key yet sends its one-time pairing code here.
        case "/pair": return .open
        case "/stt", "/v1/audio/transcriptions": return .scope(.stt)
        case "/tts", "/v1/audio/speech", "/voices", "/v1/audio/voices", "/v1/audio/models": return .scope(.tts)
        // Issue #80: addresses stay behind a key, so an unpaired device on
        // the network can't map it. Either scope will do.
        case "/server/info": return .anyKey
        default: return .anyKey
        }
    }

    /// The key a request presents: `Authorization: Bearer <key>` (as OpenAI
    /// clients send it) or `X-Voice-Hub-Token: <key>`. Headers are lowercased
    /// by the parser. Blank values count as no key.
    static func presentedToken(headers: [String: String]) -> String? {
        presentedTokens(headers: headers).first
    }

    /// Every key a request presents, Bearer first, without blanks or repeats.
    /// The old access token was accepted in either header, so a client that
    /// sends both (say an OpenAI library's placeholder key plus the real one in
    /// `X-Voice-Hub-Token`) is judged on each.
    static func presentedTokens(headers: [String: String]) -> [String] {
        var tokens: [String] = []
        if let authorization = headers["authorization"] {
            let parts = authorization.split(separator: " ", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "bearer" {
                let token = parts[1].trimmingCharacters(in: .whitespaces)
                if !token.isEmpty { tokens.append(token) }
            }
        }
        if let direct = headers["x-voice-hub-token"]?.trimmingCharacters(in: .whitespaces),
           !direct.isEmpty, !tokens.contains(direct) {
            tokens.append(direct)
        }
        return tokens
    }

    /// The key whose secret `token` is. Should two keys share a secret (the
    /// launch override set to the old token after its imported key was
    /// revoked), the one that still works wins.
    static func matchingKey(for token: String, in keys: [APIKey], now: Date) -> APIKey? {
        let matches = keys.filter { $0.isCandidate(for: token) && $0.matches(token) }
        return matches.first { $0.status(at: now) == .active } ?? matches.first
    }

    /// `decide` for a request's headers, with the key the access log names.
    ///
    /// On this Mac with "Require a key from this Mac too" off every request is
    /// let in as `.local`, whatever key it sends; `key` is then the first
    /// presented key that matches an active key (so the log still shows which
    /// script used which key), or nil.
    ///
    /// Elsewhere each presented key is tried in turn: the first one let in
    /// wins; otherwise the refusal of a key that matched (revoked, expired,
    /// wrong scope) says more than `invalid_key` for a placeholder. `key` is
    /// then the matched key, let in or refused (nil without a key or for one
    /// that matches nothing).
    static func evaluateKey(path: String, headers: [String: String], peer: ClientNetworkKind,
                            requireLocalKey: Bool, keys: [APIKey],
                            now: Date) -> (decision: APIAuthDecision, key: APIKey?) {
        let tokens = presentedTokens(headers: headers)
        if access(for: path) != .open, keylessAllowed(peer: peer, requireLocalKey: requireLocalKey) {
            let named = tokens.lazy
                .compactMap { matchingKey(for: $0, in: keys, now: now) }
                .first { $0.status(at: now) == .active }
            return (.allow(.local), named)
        }
        guard !tokens.isEmpty else {
            return (decide(path: path, presentedToken: nil, peer: peer,
                           requireLocalKey: requireLocalKey, keys: keys, now: now), nil)
        }
        var refusal: (decision: APIAuthDecision, key: APIKey?)?
        var allowedWithoutKey: APIAuthDecision?
        for token in tokens {
            let decision = decide(path: path, presentedToken: token, peer: peer,
                                  requireLocalKey: requireLocalKey, keys: keys, now: now)
            switch decision {
            case .allow(.key(let id, _, _)): return (decision, keys.first { $0.id == id })
            case .allow: allowedWithoutKey = allowedWithoutKey ?? decision   // /health
            case .deny:
                let key = matchingKey(for: token, in: keys, now: now)
                if refusal == nil || (refusal?.key == nil && key != nil) { refusal = (decision, key) }
            }
        }
        if let allowedWithoutKey { return (allowedWithoutKey, nil) }
        return refusal ?? (.deny(status: 401, reason: .invalidKey, requiredScope: nil), nil)
    }

    /// `evaluateKey` with just the key's name, for the access log.
    static func evaluate(path: String, headers: [String: String], peer: ClientNetworkKind,
                         requireLocalKey: Bool, keys: [APIKey],
                         now: Date) -> (decision: APIAuthDecision, keyName: String?) {
        let outcome = evaluateKey(path: path, headers: headers, peer: peer,
                                  requireLocalKey: requireLocalKey, keys: keys, now: now)
        return (outcome.decision, outcome.key?.name)
    }

    /// A request from this Mac while "Require a key from this Mac too" is off.
    static func keylessAllowed(peer: ClientNetworkKind, requireLocalKey: Bool) -> Bool {
        peer == .loopback && !requireLocalKey
    }

    /// 1. `/health` is allowed.
    /// 2. This Mac (loopback) with "Require a key from this Mac too" off: the
    ///    request is allowed as `.local`. A key it sends never refuses it and
    ///    never changes what it may do: refusing would protect nothing
    ///    (leaving the key out works) and would break same-Mac OpenAI clients
    ///    that always send a placeholder key; and if a key could make the
    ///    caller `.key` here, the same headers could submit a job as `.local`
    ///    and then be refused when polling it. Jobs made this way have no
    ///    owner, so any same-Mac caller may poll them.
    /// 3. Otherwise a presented key is checked: no match → `invalid_key`; a
    ///    matching revoked or expired key → `revoked_key` / `expired_key`; a
    ///    valid key without the route's scope → 403 `missing_scope`; otherwise
    ///    the key is the caller. No key → `missing_key`.
    static func decide(path: String, presentedToken: String?, peer: ClientNetworkKind,
                       requireLocalKey: Bool, keys: [APIKey], now: Date) -> APIAuthDecision {
        let access = access(for: path)
        if access == .open { return .allow(.local) }
        if keylessAllowed(peer: peer, requireLocalKey: requireLocalKey) { return .allow(.local) }
        if let token = presentedToken, !token.isEmpty {
            return checkKey(token, access: access, keys: keys, now: now)
        }
        return .deny(status: 401, reason: .missingKey, requiredScope: nil)
    }

    private static func checkKey(_ token: String, access: APIRouteAccess, keys: [APIKey],
                                 now: Date) -> APIAuthDecision {
        guard let key = matchingKey(for: token, in: keys, now: now) else {
            return .deny(status: 401, reason: .invalidKey, requiredScope: nil)
        }
        switch key.status(at: now) {
        case .revoked: return .deny(status: 401, reason: .revokedKey, requiredScope: nil)
        case .expired: return .deny(status: 401, reason: .expiredKey, requiredScope: nil)
        case .active: break
        }
        switch access {
        case .scope(let scope) where !key.scopes.contains(scope):
            return .deny(status: 403, reason: .missingScope, requiredScope: scope)
        case .anyKey where key.scopes.isEmpty:
            return .deny(status: 403, reason: .missingScope, requiredScope: nil)
        default:
            return .allow(key.caller)
        }
    }

    /// The refusal for a denied request (nil when allowed). `/v1/*` keeps the
    /// OpenAI error shape with `code` set to the reason.
    static func response(for decision: APIAuthDecision, path: String) -> VoiceModelsServer.Response? {
        guard case .deny(let status, let reason, let scope) = decision else { return nil }
        let error = status == 403 ? "forbidden" : "unauthorized"
        if path.hasPrefix("/v1/") {
            return OpenAIAudio.error(error, status: status, code: reason.rawValue)
        }
        var body: [String: Any] = ["error": error, "reason": reason.rawValue]
        if let scope { body["required_scope"] = scope.rawValue }
        return .json(body, status: status)
    }

    /// The access log's `auth` value for a decided request.
    static func accessLogAuth(for decision: APIAuthDecision, path: String) -> String {
        if access(for: path) == .open { return "open" }
        switch decision {
        case .allow(.control): return "control"
        case .allow(.local): return "local"
        case .allow(.key): return "key"
        case .deny(_, let reason, _): return reason.rawValue
        }
    }

    /// Job polling: the caller's scope must cover the job's kind, and a key
    /// caller may see only the jobs it created. Anything else is answered as
    /// an unknown job, so a key cannot learn that other jobs exist. Same-Mac
    /// callers that need no key are `.local` (whatever key they send) and see
    /// every job, so a script polls its own job with the headers it submitted.
    static func canAccessJob(caller: APICaller, kind: JobKind, owner: String?) -> Bool {
        let scope: APIScope = kind == .stt ? .stt : .tts
        guard caller.allows(scope) else { return false }
        if let keyID = caller.keyID { return keyID == owner }
        return true
    }
}

/// How the listener asks about keys. The app builds it from its key store;
/// tests can build one from a temporary store.
struct ServerAuthContext {
    /// At least one usable key exists, so the Local network / Tailscale
    /// switches may open. Read at every accept and every request.
    var hasUsableRemoteKey: () -> Bool
    /// A pairing code is waiting (#96): the switches open for it too, even
    /// with no key yet, so a new device can reach `/health` and `POST /pair`.
    /// Every other route still needs a key. Read at every accept and request.
    var pairingOpen: () -> Bool = { false }
    /// "Require a key from this Mac too", read live.
    var requireLocalKey: () -> Bool
    /// The decision for one request, from its path, headers and peer kind,
    /// with the name of the key it presented for the access log: the key let
    /// in or refused, or on this Mac (no key needed) an active key it sent.
    var evaluate: (_ path: String, _ headers: [String: String],
                   _ peer: ClientNetworkKind) -> (decision: APIAuthDecision, keyName: String?)

    init(hasUsableRemoteKey: @escaping () -> Bool, requireLocalKey: @escaping () -> Bool,
         evaluate: @escaping (_ path: String, _ headers: [String: String],
                              _ peer: ClientNetworkKind) -> (decision: APIAuthDecision, keyName: String?)) {
        self.hasUsableRemoteKey = hasUsableRemoteKey
        self.requireLocalKey = requireLocalKey
        self.evaluate = evaluate
    }

    /// A context from a bare decision; the key name comes from an allowed key.
    init(hasUsableRemoteKey: @escaping () -> Bool, requireLocalKey: @escaping () -> Bool,
         decide: @escaping (_ path: String, _ headers: [String: String],
                            _ peer: ClientNetworkKind) -> APIAuthDecision) {
        self.init(hasUsableRemoteKey: hasUsableRemoteKey, requireLocalKey: requireLocalKey,
                  evaluate: { path, headers, peer in
                      let decision = decide(path, headers, peer)
                      if case .allow(let caller) = decision { return (decision, caller.keyName) }
                      return (decision, nil)
                  })
    }

    func decide(_ path: String, _ headers: [String: String], _ peer: ClientNetworkKind) -> APIAuthDecision {
        evaluate(path, headers, peer).decision
    }

    /// Keys from `store`. An allowed request that used a key (as the caller,
    /// or named on this Mac where no key is needed) updates the key's last use.
    static func keys(_ store: APIKeyStore, pairing: PairingWindow? = nil,
                     requireLocalKey: @escaping () -> Bool) -> ServerAuthContext {
        var context = ServerAuthContext(
            hasUsableRemoteKey: { store.hasUsableRemoteKey() },
            requireLocalKey: requireLocalKey,
            evaluate: { path, headers, peer in
                let outcome = APIAuthorizer.evaluateKey(
                    path: path, headers: headers, peer: peer,
                    requireLocalKey: requireLocalKey(), keys: store.all(), now: Date())
                if case .allow = outcome.decision, let key = outcome.key {
                    store.recordUse(id: key.id, client: peer)
                }
                return (outcome.decision, outcome.key?.name)
            })
        if let pairing { context.pairingOpen = { pairing.isOpen } }
        return context
    }

    /// Whether the Local network / Tailscale switches may open right now.
    var remoteMayOpen: Bool { hasUsableRemoteKey() || pairingOpen() }

    /// No keys: this Mac only, without a key (a fresh install).
    static let localOnly = ServerAuthContext(
        hasUsableRemoteKey: { false },
        requireLocalKey: { false },
        evaluate: { path, headers, peer in
            APIAuthorizer.evaluate(path: path, headers: headers, peer: peer,
                                   requireLocalKey: false, keys: [], now: Date())
        })
}

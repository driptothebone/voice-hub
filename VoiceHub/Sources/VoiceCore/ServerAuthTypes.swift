import Foundation

/// What a named API key may do over the HTTP API. A key never grants
/// settings, history, model management or the access log: those exist only
/// on the local control channel, which no key can reach.
enum APIScope: String, CaseIterable, Codable, Comparable {
    case stt
    case tts

    static func < (lhs: APIScope, rhs: APIScope) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Who is making an API request, as decided before the request body is read.
enum APICaller: Equatable {
    /// The `voice-hub` command over the local control channel (same user).
    case control
    /// A loopback HTTP client without a key (allowed unless "Require a key
    /// from this Mac too" is on).
    case local
    /// A request that presented a valid named key.
    case key(id: String, name: String, scopes: Set<APIScope>)

    var keyID: String? {
        if case .key(let id, _, _) = self { return id }
        return nil
    }

    var keyName: String? {
        if case .key(_, let name, _) = self { return name }
        return nil
    }

    /// Whether this caller may use `scope`. Control and keyless local callers
    /// already passed the same-Mac rule, so they may use every scope.
    func allows(_ scope: APIScope) -> Bool {
        switch self {
        case .control, .local: return true
        case .key(_, _, let scopes): return scopes.contains(scope)
        }
    }
}

/// Why a request was refused. Raw values are the documented wire strings
/// (`reason` in 401/403 bodies, `auth` in the access log).
enum APIAuthReason: String, Equatable {
    case missingKey = "missing_key"
    case invalidKey = "invalid_key"
    case expiredKey = "expired_key"
    case revokedKey = "revoked_key"
    case missingScope = "missing_scope"
}

enum APIAuthDecision: Equatable {
    case allow(APICaller)
    /// `status` is 401 for a missing/invalid/expired/revoked key and 403 for
    /// a valid key without the route's scope.
    case deny(status: Int, reason: APIAuthReason, requiredScope: APIScope?)
}

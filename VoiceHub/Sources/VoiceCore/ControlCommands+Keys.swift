import Foundation
import VoiceHubControl

/// keys.list, keys.create, keys.revoke, keys.rename, network.status and
/// network.access_log (spec §3 WP-B). Only `keys.create` ever returns a
/// secret; nothing here returns a file path.
enum KeysControlCommands {
    static let handlers: [String: ControlCommandHandler] = [
        "keys.list": list,
        "keys.create": create,
        "keys.revoke": revoke,
        "keys.rename": rename,
        "network.status": networkStatus,
        "network.access_log": accessLog,
        "pairing.open": openPairing,
        "pairing.close": closePairing,
    ]

    static let defaultAccessLogLimit = 50

    // MARK: Handlers

    private static func list(_ call: ControlCall) {
        call.onMain { state in
            call.reply.succeed(listResult(state.apiKeys.all(), now: Date()))
        }
    }

    private static func create(_ call: ControlCall) {
        // #101: hands out a secret; needs the user's yes.
        guard call.consented(ControlConsent.commands["keys.create"] ?? "") else { return }
        let request: CreateRequest
        do { request = try parseCreate(call.args, now: Date()) } catch let error as ControlError {
            call.reply.fail(error); return
        } catch { call.reply.fail(.internalError, "\(error)"); return }
        call.onMain { state in
            do {
                let created = try state.createAPIKey(name: request.name, scopes: request.scopes,
                                                     expiresAt: request.expiresAt)
                call.reply.succeed(["key": keyInfo(created.key, now: Date()), "secret": .string(created.secret)])
            } catch {
                call.reply.fail(controlError(error))
            }
        }
    }

    private static func revoke(_ call: ControlCall) {
        guard let key = call.requiredString("key"), call.confirmed() else { return }
        call.onMain { state in
            do {
                call.reply.succeed(["key": keyInfo(try state.revokeAPIKey(key), now: Date())])
            } catch {
                call.reply.fail(controlError(error))
            }
        }
    }

    private static func rename(_ call: ControlCall) {
        guard let key = call.requiredString("key"), let name = call.requiredString("name") else { return }
        call.onMain { state in
            do {
                call.reply.succeed(["key": keyInfo(try state.renameAPIKey(key, to: name), now: Date())])
            } catch {
                call.reply.fail(controlError(error))
            }
        }
    }

    /// `{client, confirm: true}` (#96). The only result besides `keys.create`
    /// that holds a credential: the one-time code and its link. #101: it
    /// needs `confirm` (`--yes`), which also lets a name that is already
    /// paired be paired again, as `--yes pair` always did.
    private static func openPairing(_ call: ControlCall) {
        guard let client = call.requiredString("client"),
              call.consented(ControlConsent.commands["pairing.open"] ?? "") else { return }
        call.onMain { state in
            do {
                call.reply.succeed(try state.openPairing(client: client, replace: true))
            } catch let error as ControlError {
                call.reply.fail(error)
            } catch {
                call.reply.fail(controlError(error))
            }
        }
    }

    /// `pairing.close` → `{closed, client}`: ends the code that is waiting,
    /// like Settings' Cancel (#101 parity). Closes access, so no confirm.
    private static func closePairing(_ call: ControlCall) {
        call.onMain { state in call.reply.succeed(state.closePairing()) }
    }

    private static func networkStatus(_ call: ControlCall) {
        // The MagicDNS name (issue #80) comes from a subprocess (cached, at
        // most `TailscaleDNSName.worstCaseSeconds`): looked up here on the
        // control queue, never on main.
        let dnsName = TailscaleDNSName.shared.current()
        call.onMain { state in call.reply.succeed(state.networkStatusJSON(tailscaleDNSName: dnsName)) }
    }

    private static func accessLog(_ call: ControlCall) {
        let limit: Int
        switch accessLogLimit(call.args) {
        case .success(let value): limit = value
        case .failure(let error): call.reply.fail(error); return
        }
        // A file read: done here on the control queue, never on main.
        call.reply.succeed(VoiceAppState.accessLogJSON(ServerAccessLog.shared.entries(limit: limit)))
    }

    // MARK: Pure parts (tested)

    struct CreateRequest: Equatable {
        var name: String
        var scopes: [APIScope]
        var expiresAt: Date?
    }

    /// `{name, scopes: ["stt","tts"], expires_at: ISO-8601 | null}`. Omitted
    /// scopes mean both; a comma-separated string is accepted too.
    static func parseCreate(_ args: JSONValue, now: Date) throws -> CreateRequest {
        guard let name = args["name"]?.stringValue, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ControlError(.invalidArgument, "Missing name.", hint: "voice-hub --yes keys create <name>")
        }
        do { _ = try APIKeyStore.validName(name) } catch { throw controlError(error) }
        let rawScopes: [String]
        switch args["scopes"] {
        case nil, .null?: rawScopes = APIScope.allCases.map(\.rawValue)
        case .string(let text)?: rawScopes = text.split(separator: ",").map(String.init)
        case .array(let values)?:
            guard values.allSatisfy({ $0.stringValue != nil }) else { throw invalidScopes() }
            rawScopes = values.compactMap(\.stringValue)
        default: throw invalidScopes()
        }
        var scopes: [APIScope] = []
        for raw in rawScopes {
            guard let scope = APIScope(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw invalidScopes()
            }
            if !scopes.contains(scope) { scopes.append(scope) }
        }
        guard !scopes.isEmpty else { throw invalidScopes() }
        var expiresAt: Date?
        switch args["expires_at"] {
        case nil, .null?: expiresAt = nil
        case .string(let text)?:
            guard let date = parseInstant(text) else {
                throw ControlError(.invalidArgument, "expires_at must be an ISO-8601 time such as 2027-01-31T00:00:00Z.")
            }
            guard date > now else { throw ControlError(.invalidArgument, "The expiry date is in the past.") }
            expiresAt = date
        default:
            throw ControlError(.invalidArgument, "expires_at must be an ISO-8601 time or null.")
        }
        return CreateRequest(name: name, scopes: scopes.sorted(), expiresAt: expiresAt)
    }

    static func accessLogLimit(_ args: JSONValue) -> Result<Int, ControlError> {
        guard let raw = args["limit"], !raw.isNull else { return .success(defaultAccessLogLimit) }
        guard let limit = raw.intValue, limit >= 1 else {
            return .failure(ControlError(.invalidArgument, "limit must be a whole number of at least 1."))
        }
        return .success(min(limit, ServerAccessLog.maximumEntries))
    }

    static func listResult(_ keys: [APIKey], now: Date) -> JSONValue {
        ["keys": .array(keys.map { keyInfo($0, now: now) })]
    }

    /// KeyInfo (spec §3). Never the secret, salt or hash.
    static func keyInfo(_ key: APIKey, now: Date) -> JSONValue {
        [
            "id": .string(key.id),
            "name": .string(key.name),
            "scopes": .array(key.scopes.map { .string($0.rawValue) }),
            "created_at": ControlTime.string(key.createdAt),
            "expires_at": ControlTime.string(key.expiresAt),
            "revoked_at": ControlTime.string(key.revokedAt),
            "last_used_at": ControlTime.string(key.lastUsedAt),
            "last_client": .optional(key.lastClient),
            "status": .string(key.status(at: now).rawValue),
            "legacy": .bool(key.legacy),
            "ephemeral": .bool(key.ephemeral),
        ]
    }

    static func controlError(_ error: Error) -> ControlError {
        guard let error = error as? APIKeyStoreError else {
            return ControlError(.internalError, error.localizedDescription)
        }
        switch error {
        case .invalidName, .duplicateName, .invalidScopes, .expiryInPast, .notEditable:
            return ControlError(.invalidArgument, error.message)
        case .notFound:
            return ControlError(.notFound, error.message, hint: "voice-hub keys list")
        case .randomUnavailable, .saveFailed:
            return ControlError(.failed, error.message)
        }
    }

    private static func invalidScopes() -> ControlError {
        ControlError(.invalidArgument, APIKeyStoreError.invalidScopes.message,
                     details: ["allowed": .array(APIScope.allCases.map { .string($0.rawValue) })])
    }

    private static func parseInstant(_ text: String) -> Date? {
        if let date = ControlTime.date(text) { return date }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

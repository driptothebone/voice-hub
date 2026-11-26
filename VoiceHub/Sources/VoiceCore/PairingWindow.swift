import Foundation

/// One-time pairing (#96): `voice-hub pair <client>` opens a window; a device
/// that sends its code once to `POST /pair` gets its own key back. The code
/// lives in memory only, never on disk, in a log, in diagnostics or in
/// `network status`.
///
/// Thread-safe: the listener reads it on its accept queue (is a window open?
/// redeem a code) while the control channel opens it on main.
final class PairingWindow {
    static let lifetime: TimeInterval = 5 * 60
    static let maximumWrongCodes = 5
    static let codeLength = 8
    /// Crockford base 32: no I, L, O or U, so a code read aloud or typed
    /// from a screen is not misread.
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    /// The largest `POST /pair` body read.
    static let maximumBodyBytes = 1024

    /// What the window will make once its code is used: the key `pair` makes
    /// (both scopes, never expires), named after the client.
    struct Pending: Equatable {
        let client: String
        /// Revoke the active key with this name when the code is used
        /// (`voice-hub --yes pair <name>`, a device paired again).
        let replace: Bool
        let expiresAt: Date
    }

    enum Redemption: Equatable {
        /// The right code: the window is closed, the caller makes the key.
        case paired(Pending)
        /// A wrong code; the window closes when `triesLeft` reaches 0.
        case wrongCode(triesLeft: Int)
        /// No window: none opened, used, expired, closed or out of tries.
        /// All look the same from outside.
        case closed
    }

    /// How the last window ended on its own, for the Mac's Add a device
    /// screen (E4b, E4c). A window that was closed or replaced on purpose
    /// leaves none.
    enum Ending: Equatable {
        case used
        case expired
        case tooManyWrongCodes
    }

    /// What the Mac's Add a device screen shows: never the code.
    enum Status: Equatable {
        case none
        case waiting(Pending)
        case ended(client: String, Ending)
    }

    private struct Open {
        let code: [UInt8]
        let pending: Pending
        var wrongCodes = 0
    }

    private let lock = NSLock()
    private var window: Open?
    private var lastEnding: (client: String, ending: Ending)?
    private let now: () -> Date
    private let random: (Int) -> Data?

    /// `now` and `random` are test seams.
    init(now: @escaping () -> Date = Date.init, random: @escaping (Int) -> Data? = APIKeySecret.randomBytes) {
        self.now = now
        self.random = random
    }

    /// Opens a window for `client`, replacing any window already open. Returns
    /// the code as shown (`K7QM-2XFD`), or nil when no random bytes are available.
    func open(client: String, replace: Bool) -> (code: String, pending: Pending)? {
        guard let bytes = random(Self.codeLength), bytes.count == Self.codeLength else { return nil }
        // 256 is a multiple of 32, so the low five bits are uniform.
        let code = bytes.map { Self.alphabet[Int($0 & 31)] }
        let pending = Pending(client: client, replace: replace, expiresAt: now().addingTimeInterval(Self.lifetime))
        lock.lock()
        window = Open(code: code, pending: pending)
        lastEnding = nil
        lock.unlock()
        return (Self.display(code), pending)
    }

    /// Ends the window, used or not.
    func close() {
        lock.lock(); window = nil; lastEnding = nil; lock.unlock()
    }

    /// The window waiting, or how the last one ended.
    var status: Status {
        lock.lock(); defer { lock.unlock() }
        if let open = liveLocked() { return .waiting(open.pending) }
        if let lastEnding { return .ended(client: lastEnding.client, lastEnding.ending) }
        return .none
    }

    /// The window waiting for its code, if any (never the code).
    var pending: Pending? {
        lock.lock(); defer { lock.unlock() }
        return liveLocked()?.pending
    }

    var isOpen: Bool { pending != nil }

    /// Checks a code once. The right code closes the window and hands back
    /// what to make; the fifth wrong one closes it too.
    func redeem(_ raw: String) -> Redemption {
        let given = Self.normalized(raw)
        lock.lock(); defer { lock.unlock() }
        guard var open = liveLocked() else { return .closed }
        if let given, Self.constantTimeEqual(given, open.code) {
            window = nil
            lastEnding = (open.pending.client, .used)
            return .paired(open.pending)
        }
        open.wrongCodes += 1
        let left = Self.maximumWrongCodes - open.wrongCodes
        window = left > 0 ? open : nil
        if left <= 0 { lastEnding = (open.pending.client, .tooManyWrongCodes) }
        return .wrongCode(triesLeft: max(0, left))
    }

    /// The open window, after dropping one that has expired. Call with the lock held.
    private func liveLocked() -> Open? {
        guard let open = window else { return nil }
        if now() >= open.pending.expiresAt {
            window = nil
            lastEnding = (open.pending.client, .expired)
            return nil
        }
        return open
    }

    // MARK: - Pure parts (tested)

    /// `K7QM2XFD` → `K7QM-2XFD`.
    static func display(_ code: [UInt8]) -> String {
        let text = String(decoding: code, as: UTF8.self)
        guard text.count == codeLength else { return text }
        return String(text.prefix(4)) + "-" + String(text.suffix(4))
    }

    /// A typed code as the window holds it: case, spaces and dashes don't
    /// matter, a typed O reads as 0 and I or L as 1. Nil unless exactly
    /// `codeLength` characters of the alphabet remain.
    static func normalized(_ raw: String) -> [UInt8]? {
        var out: [UInt8] = []
        for scalar in raw.uppercased().unicodeScalars {
            switch scalar {
            case "-", " ": continue
            case "O": out.append(UInt8(ascii: "0"))
            case "I", "L": out.append(UInt8(ascii: "1"))
            default:
                guard scalar.isASCII, alphabet.contains(UInt8(scalar.value)) else { return nil }
                out.append(UInt8(scalar.value))
            }
            if out.count > codeLength { return nil }
        }
        return out.count == codeLength ? out : nil
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

// MARK: - POST /pair

/// `POST /pair` (#96): no key needed. The answers never depend on which
/// window existed: no window, a used one and an expired one are the same bytes.
enum PairingExchange {
    /// Fixed bytes (JSONSerialization's key order may vary), also sent by the
    /// listener before the body is read when no window is open.
    static let closedResponse = VoiceModelsServer.Response(
        status: 403, contentType: "application/json",
        body: Data(#"{"error":"forbidden","reason":"pairing_closed","hint":"On the server run: voice-hub --yes pair <name>"}"#.utf8))

    /// The answer to one `POST /pair` body `{"code": "K7QM-2XFD"}`.
    /// `complete` makes the key for a used code (on main, in the app) and
    /// returns it with its secret.
    static func response(body: Data, window: PairingWindow, serverID: String?,
                         complete: (PairingWindow.Pending) throws -> (key: APIKey, secret: String)) -> VoiceModelsServer.Response {
        guard body.count <= PairingWindow.maximumBodyBytes,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = object["code"] as? String else {
            return .json(["error": "bad request", "reason": "bad_body",
                          "hint": #"Send {"code": "<the code voice-hub pair shows>"}"#], status: 400)
        }
        switch window.redeem(code) {
        case .closed:
            return closedResponse
        case .wrongCode(let left):
            return .json(["error": "forbidden", "reason": "wrong_code", "tries_left": left], status: 403)
        case .paired(let pending):
            do {
                let created = try complete(pending)
                var answer: [String: Any] = ["key": created.secret, "key_name": created.key.name,
                                             "scopes": created.key.scopes.map(\.rawValue)]
                if let serverID { answer["server_id"] = serverID }
                return .json(answer)
            } catch {
                // The code is used up either way: the person runs pair again.
                let message = (error as? APIKeyStoreError)?.message ?? "The key could not be made."
                return .json(["error": "pairing_failed", "message": message,
                              "hint": "On the server run: voice-hub --yes pair \(pending.client)"], status: 500)
            }
        }
    }
}

// MARK: - voicehub://pair link

enum PairingLink {
    static let maximumAddresses = 16

    /// `voicehub://pair?code=…&id=…&name=…&platform=…&port=…&a=…&a=…`: what a
    /// client needs to find this server and pair, the addresses of the
    /// networks that are switched on, Local network first.
    static func make(code: String, server: VoiceAppState.ServerSelf, port: Int,
                     addresses: [(address: String, kind: ClientNetworkKind)]) -> String {
        var components = URLComponents()
        components.scheme = "voicehub"
        components.host = "pair"
        var items = [URLQueryItem(name: "code", value: code)]
        if let id = server.id { items.append(URLQueryItem(name: "id", value: id)) }
        if let name = server.name { items.append(URLQueryItem(name: "name", value: name)) }
        items.append(URLQueryItem(name: "platform", value: server.platform))
        items.append(URLQueryItem(name: "port", value: String(port)))
        let ordered = addresses.filter { $0.kind == .lan } + addresses.filter { $0.kind == .tailscale }
        for entry in ordered.prefix(maximumAddresses) {
            items.append(URLQueryItem(name: "a", value: entry.address))
        }
        components.queryItems = items
        // `:` in IPv6 addresses is legal in a query, but escape it so no
        // parser mistakes it for a port.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: ":", with: "%3A")
        return components.string ?? "voicehub://pair"
    }
}

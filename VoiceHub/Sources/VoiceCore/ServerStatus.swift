import Foundation

// Speech servers (issues #54, #80): what each server's light in Settings >
// Models shows, how the add/edit form is checked, and the Connect probe
// itself. Foundation only, so it is tested against a fake server on any
// platform.

/// The engines a server can run right now, from `GET /health`.
struct ServerEngines: Equatable {
    var whisper: Bool
    var kokoro: Bool
    var piper: Bool

    init(whisper: Bool, kokoro: Bool, piper: Bool) {
        self.whisper = whisper
        self.kokoro = kokoro
        self.piper = piper
    }

    init(_ health: ServerHealth) {
        self.init(whisper: health.whisper, kokoro: health.kokoro, piper: health.piper)
    }

    var speechToText: Bool { whisper }
    var readAloud: Bool { kokoro || piper }
}

/// Why a server could not be used, as the light tells it.
enum ServerOfflineCause: Equatable {
    /// No connection (refused, host down, no route, closed without answer).
    case unreachable
    /// No answer within the time limit (a dead host lands here after ~2 s).
    case timeout
    /// `403` without a key `reason`: refused before any key check.
    case refused
    /// Any other error status or an answer the API does not document.
    case error
    /// This Mac's app refused plain HTTP (App Transport Security, -1022)
    /// before asking the server: nothing reached it (issue #74).
    case blockedOnThisMac
    /// `403 network_closed` (#89): the server's switch for the network this
    /// Mac reached it on (`lan` or `tailscale`) is off. The detail line is
    /// the fix to run on the server.
    case networkClosed(network: String)
}

/// Why a server refused the key.
enum ServerKeyProblem: Equatable {
    case missing, invalid, revoked, expired
    /// Valid key without the `stt` or the `tts` scope (Connect checks both).
    case missingScope

    init(unauthorizedReason reason: String?) {
        switch reason {
        case "missing_key": self = .missing
        case "revoked_key": self = .revoked
        case "expired_key": self = .expired
        default: self = .invalid
        }
    }
}

/// One server's reachability light: always one of these, never a guess.
enum ServerLight: Equatable {
    /// The address or the key is missing.
    case notSetUp
    /// Set up, but not checked since Settings opened.
    case notChecked
    case checking
    case ready(ServerEngines)
    case offline(ServerOfflineCause)
    case badKey(ServerKeyProblem)

    /// The light's own label (EN key; FR in Localizable.strings).
    var titleKey: String {
        switch self {
        case .notSetUp: return "Not set up"
        case .notChecked: return "Not checked"
        case .checking: return "Checking…"
        case .ready: return "Ready"
        case .offline: return "Offline"
        case .badKey: return "Bad key"
        }
    }

    /// One line saying what the light means for speech (EN key).
    var detailKey: String {
        switch self {
        case .notSetUp: return "Enter the server's IP address and the pairing code it shows, then press Connect."
        case .notChecked: return "Press Connect to check this server."
        case .checking: return "Asking the server. This takes 2 seconds at most when it is offline."
        case .ready(let engines):
            switch (engines.speechToText, engines.readAloud) {
            case (true, true): return "Speech to text and read-aloud run on this server."
            case (true, false): return "Read-aloud is off on this server, so the next one or this Mac reads aloud."
            case (false, true): return "Whisper is off on this server, so the next one or this Mac transcribes."
            case (false, false): return "No speech engine is on on this server, so the next one or this Mac does the work."
            }
        case .offline(let cause):
            switch cause {
            case .unreachable: return "Can't reach this server. The next one or this Mac's models are used."
            case .timeout: return "This server didn't answer in time. The next one or this Mac's models are used."
            case .refused: return "This server refused this Mac. Check its address and network switches."
            case .error: return "This server answered with an error. The next one or this Mac's models are used."
            case .blockedOnThisMac:
                return "This Mac's copy of Voice Hub blocked the connection (App Transport Security, error -1022), so nothing reached the server. The app needs a fixed build; the server is not at fault. This Mac's models are used."
            case .networkClosed(let network):
                return network == "tailscale"
                    ? "Tailscale sharing is off on this server. On the server run: voice-hub --yes network tailscale on"
                    : "Local network sharing is off on this server. On the server run: voice-hub --yes network lan on"
            }
        case .badKey(let problem):
            switch problem {
            case .missing: return "This Mac has no key for this server. Use Pair again…"
            case .invalid: return "The server doesn't know this key. Use Pair again… to get a new one."
            case .revoked: return "This key was revoked on the server. Use Pair again… (on the server: voice-hub --yes pair <name>)."
            case .expired: return "This key has expired. Use Pair again… (on the server: voice-hub --yes pair <name>)."
            case .missingScope: return "The key needs both Speech to text and Text to speech. Use Pair again… (on the server: voice-hub --yes pair <name>)."
            }
        }
    }

    /// Only a fully working server is "good"; a partial one is a warning.
    var detailIsWarning: Bool {
        switch self {
        case .ready(let engines): return !(engines.speechToText && engines.readAloud)
        case .offline, .badKey: return true
        case .notSetUp, .notChecked, .checking: return false
        }
    }

    /// Light colour/shape group: ready, offline, bad key, or neutral.
    enum Tone: Equatable { case good, problem, warning, off }

    var tone: Tone {
        switch self {
        case .ready: return .good
        case .offline: return .problem
        case .badKey: return .warning
        case .notSetUp, .notChecked, .checking: return .off
        }
    }

    /// The light for a request that failed with `error`.
    static func from(_ error: SpeechServerError) -> ServerLight {
        switch error {
        case .notConfigured: return .notSetUp
        case .unreachable, .cancelled: return .offline(.unreachable)
        case .timeout: return .offline(.timeout)
        case .unauthorized(let reason): return .badKey(ServerKeyProblem(unauthorizedReason: reason))
        case .forbidden(let reason):
            return reason == "missing_scope" ? .badKey(.missingScope) : .offline(.refused)
        case .blockedOnThisMac: return .offline(.blockedOnThisMac)
        case .networkClosed(let network): return .offline(.networkClosed(network: network))
        case .unavailable, .serverError, .jobFailed, .badResponse, .unreadableAudio:
            return .offline(.error)
        }
    }
}

/// What Connect checks: `GET /health` (open, so it proves only that the
/// server answers, and gives its own name), then `GET /voices` (needs a valid
/// key with the `tts` scope), then an empty `POST /stt` (needs the `stt`
/// scope; no audio is sent and no job is made). Blocking: run it off the main
/// thread. Each request is bounded by the client's limits (connect ~2 s, one
/// quick request 5 s at most).
enum ServerProbe {
    struct Result: Equatable {
        var light: ServerLight
        /// The name the server reported, when it answered `/health` with one.
        var reportedName: String?
        /// The name of the key this check used, as the server's
        /// `/server/info` gave it for that key (a bound entry's check only):
        /// nil when it did not say. Saved only while the entry still names
        /// that key's item (`SpeechServerEdits.saveChecked`).
        var keyName: String? = nil
        /// The `id` the server's `/health` reported (#80): a candidate only,
        /// never proof of anything (`/health` is open). nil from an older
        /// server, or when `/health` did not answer.
        var reportedID: String? = nil
    }

    static func run(_ service: SpeechServerService) -> Result {
        let health: ServerHealth
        do { health = try service.health() } catch let error as SpeechServerError {
            return Result(light: .from(error))
        } catch {
            return Result(light: .offline(.error))
        }
        func failed(_ error: Error) -> Result {
            Result(light: (error as? SpeechServerError).map(ServerLight.from) ?? .offline(.error),
                   reportedName: health.name, reportedID: health.id)
        }
        do {
            _ = try service.voices(engine: nil)
        } catch SpeechServerError.unavailable {
            // 503 comes after the key check: the key is good, read-aloud is
            // off or busy, and `health` already says which engines are on.
        } catch {
            return failed(error)
        }
        do {
            try service.checkTranscriptionAccess()
        } catch {
            return failed(error)
        }
        return Result(light: .ready(ServerEngines(health)), reportedName: health.name, reportedID: health.id)
    }
}

/// Why Connect did not save the form. Messages never repeat what was typed.
enum ServerFormError: Error, Equatable {
    case missingHost
    case invalidHost
    case invalidPort
    case missingKey
    case invalidKey
    case keychainFailed
    case tooManyServers

    var messageKey: String {
        switch self {
        case .missingHost: return "Enter the server's IP address."
        case .invalidHost: return "Use the numeric IP address, like 100.64.0.7. Names don't work."
        case .invalidPort: return "Use a port from 1024 to 65535."
        case .missingKey: return "Paste a key made with voice-hub keys create on the server."
        case .invalidKey: return "That isn't a usable key. Paste it again without spaces."
        case .keychainFailed: return "Couldn't save the key in this Mac's Keychain."
        case .tooManyServers: return "The list is full. Remove a server first."
        }
    }
}

/// The add/edit form as typed. Checked as a whole before anything is saved.
struct ServerForm: Equatable {
    /// The user's name for the server, or "" to use the server's own.
    var name: String = ""
    var host: String
    var port: String
    /// A new key typed into the masked field, or "" to keep the saved one.
    var key: String

    struct Checked: Equatable {
        /// Cleaned; "" to use the server's own name.
        let name: String
        let endpoint: ServerEndpoint
        /// The normalized new key, or nil to keep the saved key.
        let newKey: String?
    }

    func check(hasSavedKey: Bool) -> Swift.Result<Checked, ServerFormError> {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.missingHost) }
        guard ServerAddress.normalizedHost(host) != nil else { return .failure(.invalidHost) }
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard portText.allSatisfy(\.isASCII), let number = Int(portText), SpeechServer.portRange.contains(number),
              let endpoint = ServerEndpoint(host: host, port: number) else { return .failure(.invalidPort) }
        let cleanName = SpeechServer.cleanName(name) ?? ""
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty {
            return hasSavedKey ? .success(Checked(name: cleanName, endpoint: endpoint, newKey: nil)) : .failure(.missingKey)
        }
        guard let newKey = ServerKeyFormat.normalized(typed) else { return .failure(.invalidKey) }
        return .success(Checked(name: cleanName, endpoint: endpoint, newKey: newKey))
    }
}

// The typed key must never reach a log through `print`, `dump` or interpolation.
extension ServerForm: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "ServerForm(name: \(name), host: \(host), port: \(port), key: \(key.isEmpty ? "empty" : "typed"))"
    }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["name": name, "host": host, "port": port]) }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Speech servers (issues #51, #80): a small blocking HTTP client for one
// Voice Hub server in the list, macOS or Linux (`docs/API.md`: /health,
// /voices, /stt, /tts, /jobs). Every call has a hard time limit and fails
// with a typed `SpeechServerError`, so the caller can try the next server or
// fall back to this Mac's models at once; nothing here waits on a dead
// server. Speech always goes through async jobs (submit, poll, fetch), so a
// slow job is bounded by the caller's budget and never by a held connection.
//
// The API has no cancel route: when a budget runs out the client stops
// waiting, and the server finishes (and discards, after five minutes) the job.

/// Why a server request did not produce a result. Every case means the
/// server could not do it now; `reason` is a stable short name for counting.
enum SpeechServerError: Error, Equatable, CustomStringConvertible {
    /// Servers are not selected, the address is missing or invalid, or no key is saved.
    case notConfigured
    /// The connection could not be made, or the server closed it without an answer.
    case unreachable
    /// No answer within the time limit: connecting, or the whole job's budget.
    case timeout
    /// 401: the key is missing, wrong, revoked or expired (`reason` says which).
    case unauthorized(reason: String?)
    /// 403: the key lacks the route's scope (`missing_scope`), or the request
    /// was refused before any key check (no `reason`).
    case forbidden(reason: String?)
    /// 503: the engine is off or not installed, or the server is busy.
    case unavailable(message: String?)
    /// Any other HTTP error status (400 unknown model or voice, 404, 413, 500…).
    case serverError(status: Int, message: String?)
    /// The server accepted the job, then reported it failed.
    case jobFailed(message: String?)
    /// The server answered, but not with what the API documents.
    case badResponse(detail: String)
    /// The local recording to upload could not be read.
    case unreadableAudio
    /// The caller cancelled the request.
    case cancelled
    /// This Mac's App Transport Security refused plain HTTP before anything
    /// was sent (NSURLError -1022). A problem with this build of the app
    /// (`Info-Voice.plist`), never with the server (issue #74).
    case blockedOnThisMac
    /// `403 network_closed` (#89): the server's switch for this network
    /// (`lan` or `tailscale`) is off. Sent before any key is read, so it
    /// says nothing about the key.
    case networkClosed(network: String)

    var reason: String {
        switch self {
        case .notConfigured: return "not_configured"
        case .unreachable: return "unreachable"
        case .timeout: return "timeout"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .unavailable: return "unavailable"
        case .serverError: return "server_error"
        case .jobFailed: return "job_failed"
        case .badResponse: return "bad_response"
        case .unreadableAudio: return "unreadable_audio"
        case .cancelled: return "cancelled"
        case .blockedOnThisMac: return "blocked_on_this_mac"
        case .networkClosed: return "network_closed"
        }
    }

    /// For logs and diagnostics. Never contains the key, audio or text, and
    /// never remote text: the client keeps no server `error` text in these
    /// cases (`message` is always nil), `reason` on 401/403 is one of the
    /// documented codes, and `badResponse` details are fixed strings.
    var description: String {
        func with(_ detail: String?) -> String { detail.map { "\(reason) (\($0))" } ?? reason }
        switch self {
        case .unauthorized(let reason), .forbidden(let reason): return with(reason.flatMap(Self.safeAuthReason))
        case .serverError(let status, _): return with("HTTP \(status)")
        case .badResponse(let detail): return with(detail)
        case .blockedOnThisMac: return with("plain HTTP refused by App Transport Security, NSURLError -1022")
        case .networkClosed(let network): return with(network)
        default: return reason
        }
    }

    /// The `reason` codes of 401/403 answers (`docs/API.md`). Anything else
    /// from a server is dropped, never kept.
    static let authReasons: Set<String> = ["missing_key", "invalid_key", "revoked_key", "expired_key", "missing_scope"]

    static func safeAuthReason(_ reason: String) -> String? {
        authReasons.contains(reason) ? reason : nil
    }
}

/// Time limits. `connect` is short so an unreachable server fails in about two
/// seconds; it bounds connecting and any silence on one request.
struct ServerTimeLimits: Equatable {
    var connect: TimeInterval = 2
    /// Hard limit for one small request (health, voices, one job poll).
    var quickRequest: TimeInterval = 5
    var pollInterval: TimeInterval = 0.25

    static let standard = ServerTimeLimits()
}

struct ServerHealth: Equatable {
    let status: String
    let version: String?
    /// Engines the server can run right now (installed and switched on).
    let whisper: Bool
    let kokoro: Bool
    let piper: Bool
    /// The server's own name (`name`, issue #80), cleaned; nil from servers
    /// that do not report one.
    var name: String? = nil
    /// The server ID (`id`, #80), canonical; nil from an older server (or
    /// an `id` that is not a UUID). Only a candidate: `/health` is open, so
    /// this never binds anything by itself (`ServerHealthCandidate`).
    var id: String? = nil
    /// `linux` or `macos`, when reported.
    var platform: String? = nil
    /// `pairing` (#96): true while the server waits for a pairing code;
    /// nil from a server that predates pairing codes.
    var pairing: Bool? = nil

    var candidate: ServerHealthCandidate { id.map(ServerHealthCandidate.candidate) ?? .olderServer }
}

/// A request that failed before any byte of it reached the server (refused,
/// no route, the connect timed out, App Transport Security), from a client
/// with `reportsUnsentFailures` on. The path router answers it by trying the
/// same server's next path (#80, design §2 "Requests"); `error` is the
/// failure the request would otherwise have thrown.
struct ServerRequestNotSent: Error, Equatable {
    let error: SpeechServerError
}

struct ServerVoice: Equatable {
    let id: String
    let name: String?
}

struct ServerVoiceList: Equatable {
    let engine: String?
    let defaultVoice: String?
    let voices: [ServerVoice]
}

enum ServerJobState: String, Equatable {
    case queued, running, done, failed
}

/// `GET /jobs/{id}` as documented in `docs/API.md` (only the fields we use).
struct ServerJob: Equatable {
    let id: String
    let kind: String?
    let engine: String?
    let state: ServerJobState
    let text: String?
    let error: String?
    let queuePosition: Int?
    let elapsedMs: Int?
}

struct ServerTranscript: Equatable {
    let text: String
    let jobID: String
    let elapsedMs: Int?
    /// Which server in the list made it; set by `SpeechServerRouter`.
    var server: SpeechServerRef? = nil
}

/// A read-aloud request. nil fields take the server's defaults; explicit values
/// are strict on the server (an unknown voice is `400`, never replaced).
struct ServerSpeechRequest: Equatable {
    var text: String
    var engine: String?
    var voice: String?
    /// `wav` (the default), `ogg` or `opus`.
    var format: String?
}

struct ServerSynthesizedAudio: Equatable {
    let audio: Data
    let contentType: String?
    let jobID: String?
    /// Which server in the list made it; set by `SpeechServerRouter`.
    var server: SpeechServerRef? = nil
}

/// The one interface the routing and queue pieces build on. Every call
/// blocks: run it off the main thread. `budget` bounds the whole call
/// (upload, queue, work, download); `isCancelled` is checked while waiting.
protocol SpeechServerService: AnyObject {
    func health() throws -> ServerHealth
    func voices(engine: String?) throws -> ServerVoiceList
    func transcribe(audioFile: URL, model: String?, language: String?,
                    budget: TimeInterval, isCancelled: (() -> Bool)?) throws -> ServerTranscript
    func synthesize(_ request: ServerSpeechRequest, budget: TimeInterval,
                    isCancelled: (() -> Bool)?) throws -> ServerSynthesizedAudio
    /// One poll of a job this key created (`404` once it expires).
    func job(id: String) throws -> ServerJob
    /// Whether the key may transcribe (`stt` scope) without sending audio:
    /// an empty `POST /stt`, which the server refuses with 401/403 when the
    /// key is not good for it, and otherwise with 400 or 503 (it checks the
    /// key from the headers first, and makes no job). Throws the refusal.
    func checkTranscriptionAccess() throws
    /// `GET /server/info` with this key (#80): the server's ID, addresses,
    /// offers and the key's name. An older server answers `404`
    /// (`serverError`); a reply without a UUID `id` is `badResponse`.
    func serverInfo() throws -> ServerInfoReport
    /// `POST /pair` (#96) with a one-time code, sent with no key. Never
    /// throws: every outcome, including "the answer was lost", is a case.
    func pair(code: String) -> ServerPairAnswer
}

/// The key a server handed over for a used pairing code (`POST /pair`).
/// It goes to the Keychain and nowhere else: never into a description,
/// `dump`, a log or an error.
struct ServerPairedKey: Equatable, CustomStringConvertible, CustomReflectable {
    let key: String
    /// The name the server gave it (`voice-hub --yes pair <name>`), cleaned.
    let keyName: String?
    /// The server ID, canonical; nil when not reported.
    let serverID: String?

    var description: String { "ServerPairedKey(\(keyName ?? "unnamed"))" }
    var customMirror: Mirror { Mirror(self, children: ["keyName": keyName as Any, "serverID": serverID as Any]) }
}

/// What `POST /pair` came to (#96, design §3 "POST /pair").
enum ServerPairAnswer: Equatable {
    /// `200`: the code was right; this is the device's own key.
    case paired(ServerPairedKey)
    /// `403 wrong_code`: the window stays open with `triesLeft` tries.
    case wrongCode(triesLeft: Int?)
    /// `403 pairing_closed`: no window, a used code or an expired one.
    case closed
    /// `404`: an older server with no pairing codes.
    case notOffered
    /// `403 network_closed` for that network (#89).
    case networkClosed(network: String)
    /// Nothing reached the server (refused, no route, ATS): nothing happened there.
    case notSent(SpeechServerError)
    /// The code may have been used, but no key came back: a lost answer, a
    /// `500 pairing_failed`, or a reply that is not what the API documents.
    /// The server may hold a key for this device that this Mac doesn't have.
    case lost
}

extension SpeechServerService {
    /// Services that predate `/server/info` (test stand-ins) answer as an
    /// older server does.
    func serverInfo() throws -> ServerInfoReport {
        throw SpeechServerError.serverError(status: 404, message: nil)
    }

    /// Services that predate pairing codes (test stand-ins) answer as an
    /// older server does.
    func pair(code: String) -> ServerPairAnswer { .notOffered }

    func transcribe(audioFile: URL, model: String? = nil, language: String? = nil,
                    budget: TimeInterval) throws -> ServerTranscript {
        try transcribe(audioFile: audioFile, model: model, language: language, budget: budget, isCancelled: nil)
    }

    func synthesize(_ request: ServerSpeechRequest, budget: TimeInterval) throws -> ServerSynthesizedAudio {
        try synthesize(request, budget: budget, isCancelled: nil)
    }
}

final class SpeechServerClient: SpeechServerService {
    let endpoint: ServerEndpoint
    let limits: ServerTimeLimits
    /// nil: a client for the open `/health` only, which sends no key at all
    /// (a path round asks `/health` before it knows who answers, #80 §2).
    private let key: String?
    private let session: URLSession
    /// A submit (`POST /stt`, `POST /tts`) that fails before any byte of it
    /// was sent throws `ServerRequestNotSent` instead of the bare error, so
    /// the path router can try the server's next path. Off by default: the
    /// one-address routing (#85) sees exactly the errors it always did.
    var reportsUnsentFailures = false

    init(endpoint: ServerEndpoint, key: String, limits: ServerTimeLimits = .standard) {
        self.endpoint = endpoint
        self.key = key
        self.limits = limits
        session = Self.makeSession(limits)
    }

    /// A client that sends no key: only `health()` is meant for it.
    init(healthOnly endpoint: ServerEndpoint, limits: ServerTimeLimits = .standard) {
        self.endpoint = endpoint
        self.key = nil
        self.limits = limits
        session = Self.makeSession(limits)
    }

    private static func makeSession(_ limits: ServerTimeLimits) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limits.connect
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // `waitsForConnectivity` stays false (the default): no network means
        // an immediate error, never a wait. Redirects are refused: this API
        // has none, and following one would carry the key to another origin.
        return URLSession(configuration: configuration, delegate: RedirectRefusal(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// A client for one saved server and its key, or `.notConfigured` when
    /// its address is not usable or no key is saved for it.
    static func configured(server: SpeechServer, keyStore: ServerKeyStore,
                           limits: ServerTimeLimits = .standard) throws -> SpeechServerClient {
        guard let endpoint = server.endpoint,
              let key = try? keyStore.loadKey(server: server.keyAccount) else { throw SpeechServerError.notConfigured }
        return SpeechServerClient(endpoint: endpoint, key: key, limits: limits)
    }

    // MARK: SpeechServerService

    func health() throws -> ServerHealth {
        let json = try object(try send(request("GET", "/health"), deadline: quickDeadline()), expecting: [200])
        guard let status = json["status"] as? String else { throw SpeechServerError.badResponse(detail: "health without status") }
        return ServerHealth(status: status, version: json["version"] as? String,
                            whisper: json["whisper"] as? Bool ?? false,
                            kokoro: json["kokoro"] as? Bool ?? false,
                            piper: json["piper"] as? Bool ?? false,
                            name: SpeechServer.cleanName(json["name"] as? String),
                            id: (json["id"] as? String).flatMap(ServerInfoReport.canonicalID),
                            platform: (json["platform"] as? String).flatMap { ["linux", "macos"].contains($0) ? $0 : nil },
                            pairing: json["pairing"] as? Bool)
    }

    /// `POST /pair` with no key (#96). The code is sent once and is never
    /// kept, logged or put into an error; nor is the key that comes back.
    func pair(code: String) -> ServerPairAnswer {
        var post = request("POST", "/pair")
        post.setValue(nil, forHTTPHeaderField: "Authorization")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["code": code]) else { return .lost }
        post.httpBody = body
        let reply: Reply
        do {
            reply = try transfer(post, upload: nil, deadline: quickDeadline(), isCancelled: nil)
        } catch let failure as Unsent {
            return .notSent(failure.error)
        } catch {
            return .lost
        }
        return Self.pairAnswer(reply)
    }

    /// The documented answers of `POST /pair`; anything else after the code
    /// was sent is `lost` (it may have been used).
    static func pairAnswer(_ reply: Reply) -> ServerPairAnswer {
        let json = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
        switch reply.status {
        case 200:
            guard let raw = json?["key"] as? String, let key = ServerKeyFormat.normalized(raw) else { return .lost }
            return .paired(ServerPairedKey(key: key,
                                           keyName: (json?["key_name"] as? String).flatMap(ServerInfoReport.cleanKeyName),
                                           serverID: (json?["server_id"] as? String).flatMap(ServerInfoReport.canonicalID)))
        case 403:
            switch json?["reason"] as? String {
            case "wrong_code"?:
                let left = (json?["tries_left"] as? Int).map { max(0, $0) }
                return .wrongCode(triesLeft: left)
            case "pairing_closed"?:
                return .closed
            default:
                if case .networkClosed(let network) = statusError(reply) { return .networkClosed(network: network) }
                return .lost
            }
        case 404:
            return .notOffered
        default:
            return .lost
        }
    }

    func serverInfo() throws -> ServerInfoReport {
        let reply = try send(request("GET", "/server/info"), deadline: quickDeadline())
        guard reply.status == 200 else { throw Self.statusError(reply) }
        guard let report = ServerInfoReport.parse(reply.body) else {
            throw SpeechServerError.badResponse(detail: "server info without a server ID")
        }
        return report
    }

    func checkTranscriptionAccess() throws {
        var probe = request("POST", "/stt")
        probe.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        probe.httpBody = Data()
        let reply = try send(probe, deadline: quickDeadline())
        guard !Self.acceptedTranscriptionProbe(reply) else { return }
        throw Self.statusError(reply)
    }

    /// The answers `POST /stt` gives only after the key was accepted with
    /// the `stt` scope (`VoiceAppState.submitSTT`, the same on macOS and
    /// Linux): `400 empty body`, `400 unsupported language code …` (a saved
    /// language that server refuses) and `503 whisper disabled`. The same
    /// statuses from the listener's own checks before the key (a framing
    /// `400`, a busy `503`) say nothing about the key, so the `error` text
    /// is compared here; it is never kept.
    static func acceptedTranscriptionProbe(_ reply: Reply) -> Bool {
        let error = ((try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any])?["error"] as? String
        switch (reply.status, error) {
        case (400, "empty body"?), (503, "whisper disabled"?): return true
        case (400, let text?): return text.hasPrefix("unsupported language code")
        default: return false
        }
    }

    func voices(engine: String?) throws -> ServerVoiceList {
        let query = engine.map { [URLQueryItem(name: "engine", value: $0)] } ?? []
        let json = try object(try send(request("GET", "/voices", query: query), deadline: quickDeadline()), expecting: [200])
        guard let entries = json["voices"] as? [[String: Any]] else {
            throw SpeechServerError.badResponse(detail: "voices without a list")
        }
        let voices = entries.compactMap { entry -> ServerVoice? in
            guard let id = entry["id"] as? String else { return nil }
            return ServerVoice(id: id, name: entry["name"] as? String)
        }
        return ServerVoiceList(engine: json["engine"] as? String, defaultVoice: json["default"] as? String, voices: voices)
    }

    func transcribe(audioFile: URL, model: String?, language: String?,
                    budget: TimeInterval, isCancelled: (() -> Bool)?) throws -> ServerTranscript {
        let deadline = Date().addingTimeInterval(budget)
        // Read into memory (not mapped: the queue may move the file while we
        // upload) so the request always has a Content-Length. The recording
        // itself stays where the caller saved it.
        guard let audio = try? Data(contentsOf: audioFile), !audio.isEmpty else {
            throw SpeechServerError.unreadableAudio
        }
        var query = [URLQueryItem(name: "async", value: "1")]
        if let model, !model.isEmpty { query.append(URLQueryItem(name: "model", value: model)) }
        if let language, !language.isEmpty { query.append(URLQueryItem(name: "language", value: language)) }
        var submit = request("POST", "/stt", query: query)
        submit.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let reply = try send(submit, upload: audio, deadline: deadline, isCancelled: isCancelled, isSubmit: true)
        let accepted = try object(reply, expecting: [200, 202])
        if reply.status == 200 {
            // A server that answered synchronously: {"text": …, "id": …}.
            guard let text = accepted["text"] as? String else { throw SpeechServerError.badResponse(detail: "stt without text") }
            return ServerTranscript(text: text, jobID: accepted["id"] as? String ?? "", elapsedMs: nil)
        }
        let job = try waitForJob(try Self.job(from: accepted), deadline: deadline, isCancelled: isCancelled)
        guard let text = job.text else { throw SpeechServerError.badResponse(detail: "finished stt job without text") }
        return ServerTranscript(text: text, jobID: job.id, elapsedMs: job.elapsedMs)
    }

    func synthesize(_ speech: ServerSpeechRequest, budget: TimeInterval,
                    isCancelled: (() -> Bool)?) throws -> ServerSynthesizedAudio {
        let deadline = Date().addingTimeInterval(budget)
        var body: [String: Any] = ["text": speech.text, "async": true]
        if let engine = speech.engine, !engine.isEmpty { body["engine"] = engine }
        if let voice = speech.voice, !voice.isEmpty { body["voice"] = voice }
        if let format = speech.format, !format.isEmpty { body["format"] = format }
        var submit = request("POST", "/tts")
        submit.setValue("application/json", forHTTPHeaderField: "Content-Type")
        submit.httpBody = try JSONSerialization.data(withJSONObject: body)
        let reply = try send(submit, deadline: deadline, isCancelled: isCancelled, isSubmit: true)
        if reply.status == 200, !Self.isJSON(reply) {
            // A server that answered synchronously with the audio itself.
            return try Self.audio(from: reply, format: speech.format, jobID: nil)
        }
        let job = try waitForJob(try Self.job(from: try object(reply, expecting: [202])),
                                 deadline: deadline, isCancelled: isCancelled)
        let result = try send(request("GET", "/jobs/\(job.id)/result"), deadline: deadline, isCancelled: isCancelled)
        guard result.status == 200 else { throw Self.statusError(result) }
        return try Self.audio(from: result, format: speech.format, jobID: job.id)
    }

    func job(id: String) throws -> ServerJob {
        guard Self.isSafeJobID(id) else { throw SpeechServerError.badResponse(detail: "invalid job id") }
        return try Self.job(from: try object(try send(request("GET", "/jobs/\(id)"), deadline: quickDeadline()),
                                             expecting: [200]))
    }

    // MARK: Jobs

    private func waitForJob(_ submitted: ServerJob, deadline: Date, isCancelled: (() -> Bool)?) throws -> ServerJob {
        var job = submitted
        while true {
            switch job.state {
            case .done: return job
            case .failed: throw SpeechServerError.jobFailed(message: nil) // the server's text is never kept
            case .queued, .running: break
            }
            let pause = min(limits.pollInterval, deadline.timeIntervalSinceNow)
            guard pause > 0 else { throw SpeechServerError.timeout }
            Thread.sleep(forTimeInterval: pause)
            if isCancelled?() == true { throw SpeechServerError.cancelled }
            guard deadline.timeIntervalSinceNow > 0 else { throw SpeechServerError.timeout }
            let poll = try send(request("GET", "/jobs/\(job.id)"), deadline: min(deadline, quickDeadline()),
                                isCancelled: isCancelled)
            let next = try Self.job(from: try object(poll, expecting: [200]))
            guard next.id == job.id else { throw SpeechServerError.badResponse(detail: "poll answered for another job") }
            job = next
        }
    }

    static func job(from json: [String: Any]) throws -> ServerJob {
        guard let id = json["id"] as? String, isSafeJobID(id) else {
            throw SpeechServerError.badResponse(detail: "job without a valid id")
        }
        guard let raw = json["state"] as? String, let state = ServerJobState(rawValue: raw) else {
            throw SpeechServerError.badResponse(detail: "job without a known state")
        }
        return ServerJob(id: id, kind: json["kind"] as? String, engine: json["engine"] as? String, state: state,
                     text: json["text"] as? String, error: json["error"] as? String,
                     queuePosition: json["queue_position"] as? Int, elapsedMs: json["elapsed_ms"] as? Int)
    }

    /// Job ids go into a URL path; the server makes UUIDs.
    static func isSafeJobID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
        }
    }

    // MARK: HTTP

    struct Reply {
        let status: Int
        let contentType: String?
        let body: Data
    }

    private func quickDeadline() -> Date { Date().addingTimeInterval(limits.quickRequest) }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: limits.connect)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Sends one request and waits for its answer until `deadline` at most.
    /// `isSubmit`: the request that hands the audio or text over; with
    /// `reportsUnsentFailures` on, its failure before any byte was sent is
    /// `ServerRequestNotSent`.
    private func send(_ request: URLRequest, upload: Data? = nil, deadline: Date,
                      isCancelled: (() -> Bool)? = nil, isSubmit: Bool = false) throws -> Reply {
        let reply: Reply
        do {
            reply = try transfer(request, upload: upload, deadline: deadline, isCancelled: isCancelled)
        } catch let failure as Unsent {
            guard isSubmit, reportsUnsentFailures else { throw failure.error }
            throw ServerRequestNotSent(error: failure.error)
        }
        // `403 network_closed` is answered before the server reads the
        // request (#89): nothing of it was used.
        if isSubmit, reportsUnsentFailures, case .networkClosed = Self.statusError(reply), reply.status == 403 {
            throw ServerRequestNotSent(error: Self.statusError(reply))
        }
        return reply
    }

    /// A transport failure that happened before any byte of the request
    /// reached the server (`failedBeforeSending`).
    private struct Unsent: Error { let error: SpeechServerError }

    /// Whether a transport failure happened before any byte of the request
    /// reached the server, so another path of the same server may take it
    /// without the work being done twice. Only failures that cannot happen
    /// once a connection exists count: refused, no host or route, no
    /// network, this Mac's ATS refusal. A timeout counts only where the task
    /// counts the body bytes it wrote (Darwin) and none were; swift-corelibs
    /// leaves `countOfBytesSent` at 0 even after a whole upload, so there a
    /// timeout is never taken for one (it goes to the next server instead).
    static func failedBeforeSending(_ error: Error, bytesSent: Int64) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
             -1022: // NSURLErrorAppTransportSecurityRequiresSecureConnection
            return true
        case NSURLErrorTimedOut:
            #if canImport(Darwin)
            return bytesSent == 0
            #else
            return false
            #endif
        default:
            return false
        }
    }

    private func transfer(_ request: URLRequest, upload: Data?, deadline: Date,
                          isCancelled: (() -> Bool)?) throws -> Reply {
        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)
        let finish: @Sendable (Data?, URLResponse?, Error?) -> Void = { data, response, error in
            if let error {
                box.result = .failure(Self.transportError(error))
                box.transportError = error
            } else if let http = response as? HTTPURLResponse {
                box.result = .success(Reply(status: http.statusCode,
                                            contentType: http.value(forHTTPHeaderField: "Content-Type"),
                                            body: data ?? Data()))
            } else {
                box.result = .failure(.badResponse(detail: "not an HTTP response"))
            }
            done.signal()
        }
        let task = upload.map { session.uploadTask(with: request, from: $0, completionHandler: finish) }
            ?? session.dataTask(with: request, completionHandler: finish)
        task.resume()
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { task.cancel(); throw SpeechServerError.timeout }
            if isCancelled?() == true { task.cancel(); throw SpeechServerError.cancelled }
            if done.wait(timeout: .now() + min(remaining, 0.1)) == .success { break }
        }
        guard let result = box.result else { throw SpeechServerError.badResponse(detail: "no result") }
        switch result {
        case .success(let reply): return reply
        case .failure(let error):
            if let raw = box.transportError, Self.failedBeforeSending(raw, bytesSent: task.countOfBytesSent) {
                throw Unsent(error: error)
            }
            throw error
        }
    }

    /// Answers every redirect with "do not follow", so the 3xx itself comes
    /// back as the reply (and becomes `bad_response`). Nothing is re-sent.
    private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private final class ReplyBox: @unchecked Sendable {
        var result: Result<Reply, SpeechServerError>?
        var transportError: Error?
    }

    /// The JSON object of a reply with one of the expected statuses; any other
    /// status becomes its typed error.
    private func object(_ reply: Reply, expecting statuses: Set<Int>) throws -> [String: Any] {
        guard statuses.contains(reply.status) else { throw Self.statusError(reply) }
        guard let json = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else {
            throw SpeechServerError.badResponse(detail: "HTTP \(reply.status) without a JSON object")
        }
        return json
    }

    static func statusError(_ reply: Reply) -> SpeechServerError {
        // Server `error` text is never kept (it can echo the key or the
        // submitted text); only an allowlisted auth `reason` is.
        let json = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
        let reason = (json?["reason"] as? String).flatMap(SpeechServerError.safeAuthReason)
        switch reply.status {
        case 401: return .unauthorized(reason: reason)
        case 403 where json?["error"] as? String == "network_closed":
            // #89: only the two documented networks are kept.
            guard let network = json?["network"] as? String, ["lan", "tailscale"].contains(network) else {
                return .forbidden(reason: nil)
            }
            return .networkClosed(network: network)
        case 403: return .forbidden(reason: reason)
        case 503: return .unavailable(message: nil)
        case 408: return .timeout
        case 300..<400: return .badResponse(detail: "redirect refused (HTTP \(reply.status))")
        case 200..<300: return .badResponse(detail: "unexpected HTTP \(reply.status)")
        default: return .serverError(status: reply.status, message: nil)
        }
    }

    static func transportError(_ error: Error) -> SpeechServerError {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return .unreachable }
        switch error.code {
        case NSURLErrorTimedOut: return .timeout
        case NSURLErrorCancelled: return .cancelled
        case NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse, NSURLErrorCannotDecodeRawData,
             NSURLErrorCannotDecodeContentData:
            return .badResponse(detail: "malformed HTTP response")
        case -1022: // NSURLErrorAppTransportSecurityRequiresSecureConnection
            // Plain HTTP refused by the app's ATS settings (Info-Voice.plist)
            // before any byte left this Mac: a build problem, not a server
            // problem, so it gets its own light text (issue #74).
            return .blockedOnThisMac
        default:
            // Refused, host down, network lost, closed without an answer.
            return .unreachable
        }
    }

    private static func isJSON(_ reply: Reply) -> Bool {
        reply.contentType?.lowercased().hasPrefix("application/json") == true
    }

    private static let wavTypes: Set<String> = ["audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave"]
    private static let oggTypes: Set<String> = ["audio/ogg", "audio/opus", "application/ogg"]

    /// A 200 answer accepted as speech only when its media type says WAV or
    /// Ogg and its body is a complete file of that kind (`ServerAudioCheck`:
    /// headers parse and the lengths they declare are all there), matching
    /// the requested `format`, if any. An HTML proxy page, plain text, a
    /// signature or header without its audio, or a cut-off file is `bad_response`.
    static func audio(from reply: Reply, format: String?, jobID: String?) throws -> ServerSynthesizedAudio {
        let type = reply.contentType?.split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let isWAV = wavTypes.contains(type) && ServerAudioCheck.isCompleteWAV(reply.body)
        let isOgg = oggTypes.contains(type) && ServerAudioCheck.isCompleteOggOpus(reply.body)
        let wanted = format?.lowercased() ?? ""
        let formatOK = wanted.isEmpty ? true : (wanted == "wav" ? isWAV : isOgg)
        let valid = formatOK && (isWAV || isOgg)
        guard valid else { throw SpeechServerError.badResponse(detail: "result is not supported audio") }
        return ServerSynthesizedAudio(audio: reply.body, contentType: reply.contentType, jobID: jobID)
    }
}

// The key must never reach a log through `print`, `dump` or string interpolation.
extension SpeechServerClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "SpeechServerClient(\(endpoint.baseURL.absoluteString))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["endpoint": endpoint.baseURL.absoluteString]) }
}

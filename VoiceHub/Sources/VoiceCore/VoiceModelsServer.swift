import Foundation
#if canImport(Network)
import Network
#else
import PosixNetwork  // Linux: the same listener on POSIX sockets
#endif

/// A tiny dependency-free HTTP/1.1 server that exposes Voice Hub's models on
/// loopback by default, or on a private network when the user opts in. It serves
/// Whisper STT and local TTS through `/stt`, `/tts`, and `/health`.
///
/// Concurrency is NOT decided here: the handler is given a completion callback
/// and responds whenever it is ready (immediately for an async submit, or later
/// once the job finishes for a synchronous caller). Scheduling + per-engine
/// parallelism live in `JobManager`. This server just parses HTTP, hands the
/// request to the handler, and writes back the response — so accepting new
/// connections is never blocked by an in-flight model call.
///
/// Built on `Network.framework` (`NWListener`) so there are no third-party
/// dependencies and nothing to vendor/sign. The app is non-sandboxed, so binding
/// a listener needs no entitlement (macOS may show a one-time firewall prompt).
final class VoiceModelsServer {
    enum ListenerState: Equatable {
        case starting
        case ready
        case failed(String)
        case stopped
    }

    static let maximumRequestBodyBytes = 512 * 1024 * 1024
    private static let maximumRequestHeaderBytes = 64 * 1024
    private static let maximumConcurrentConnections = 16
    private static let maximumInFlightBodyBytes = 512 * 1024 * 1024
    static let requestHeaderTimeoutSeconds: TimeInterval = 5
    static let requestBodyProgressTimeoutSeconds: TimeInterval = 5

    /// One minute of setup slack plus an average 64 KiB/s upload budget, capped
    /// at one hour. A 30-minute 16 kHz mono PCM WAV (~58 MB) gets ~16 minutes
    /// to upload; LAN/Tailscale transfers need not run at real-time audio speed.
    static func requestBodyUploadTimeoutSeconds(contentLength: Int) -> TimeInterval {
        min(3600, 60 + Double(contentLength) / (64 * 1024))
    }

    struct ContentLengthValidation {
        let length: Int?
        let status: Int?
    }

    struct Request {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
        /// Who sent it, decided before the body was read (named key, keyless
        /// loopback, or the local control channel).
        var caller: APICaller = .local
    }

    struct Response {
        var status: Int = 200
        var contentType: String = "application/json"
        var body: Data = Data()

        static func json(_ object: [String: Any], status: Int = 200) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Response(status: status, contentType: "application/json", body: data)
        }
    }

    /// What the access log keeps about one connection until it is answered.
    private struct AccessContext {
        let ip: String
        let kind: ClientNetworkKind
        let started: Date
        var method = "-"
        var path = ""
        var keyName: String?
        var auth: String?
    }

    private let port: NWEndpoint.Port
    /// The configured Local network / Tailscale switches.
    private let bindScope: ServerBindScope
    /// What the listener was bound for (`bindScope` only while a usable key existed).
    private(set) var boundScope: ServerBindScope = .loopback
    private let auth: ServerAuthContext
    private let classifyPeer: (String) -> ClientNetworkKind?
    private let listenHostOverride: String?
    private let stateChanged: (ListenerState) -> Void
    private let bodyUploadTimeout: (Int) -> TimeInterval
    private let handler: (Request, @escaping (Response) -> Void) -> Void
    private let log: (String) -> Void
    private let acceptQueue = DispatchQueue(label: "voicehub.server.accept")
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:] {
        didSet {
            inFlightLock.lock()
            inFlight = activeConnections.count
            inFlightLock.unlock()
        }
    }
    private let inFlightLock = NSLock()
    private var inFlight = 0
    private var reservedBodyBytes: [ObjectIdentifier: Int] = [:]
    private var receiveDeadlineGenerations: [ObjectIdentifier: UInt64] = [:]
    private var bodyUploadDeadlines: [ObjectIdentifier: DispatchTime] = [:]
    private var accessContexts: [ObjectIdentifier: AccessContext] = [:]
    /// `403 network_closed` answers still holding their socket (accept queue).
    private var closedNetworkAnswers = 0
    static let maximumClosedNetworkAnswers = 16
    private let accessLog: ServerAccessLog
    private(set) var isRunning = false

    /// Connections accepted and not yet answered, readable from any thread.
    /// `stop()` cuts these off, so the app waits for zero before it rebinds
    /// for a key change (a long same-Mac transcription must not be lost).
    var requestsInFlight: Int {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlight
    }

    /// The app's peer classifier: by address range, with container and VM
    /// bridge subnets excluded from the Local network (#89).
    static func defaultClassifyPeer(_ address: String) -> ClientNetworkKind? {
        NetworkInterfaces.classifyPeer(address)
    }

    /// `classifyPeer` and `listenHostOverride` are test seams: integration tests
    /// keep the real listener on 127.0.0.1 and make its peers look like Local
    /// network or Tailscale clients. The app uses the defaults.
    init(port: UInt16, bindScope: ServerBindScope = .loopback,
         log: @escaping (String) -> Void = { _ in },
         accessLog: ServerAccessLog = .shared,
         auth: ServerAuthContext = .localOnly,
         classifyPeer: @escaping (String) -> ClientNetworkKind? = VoiceModelsServer.defaultClassifyPeer,
         listenHostOverride: String? = nil,
         bodyUploadTimeout: @escaping (Int) -> TimeInterval = VoiceModelsServer.requestBodyUploadTimeoutSeconds,
         stateChanged: @escaping (ListenerState) -> Void = { _ in },
         handler: @escaping (Request, @escaping (Response) -> Void) -> Void) {
        self.port = NWEndpoint.Port(rawValue: port) ?? 8788
        self.bindScope = bindScope
        self.log = log
        self.accessLog = accessLog
        self.auth = auth
        self.classifyPeer = classifyPeer
        self.listenHostOverride = listenHostOverride
        self.bodyUploadTimeout = bodyUploadTimeout
        self.stateChanged = stateChanged
        self.handler = handler
    }

    /// The scope admission uses right now: remote switches open only while a
    /// usable key exists or a pairing code waits (#96), so revoking the last
    /// key, or a code that ends unused, closes them at once.
    private var effectiveScope: ServerBindScope {
        bindScope.effective(hasUsableRemoteKey: auth.remoteMayOpen)
    }

    func start() {
        guard listener == nil else { return }
        stateChanged(.starting)
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        boundScope = effectiveScope
        do {
            if let host = listenHostOverride ?? boundScope.bindHost {
                params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
                listener = try NWListener(using: params)
            } else {
                listener = try NWListener(using: params, on: port)
            }
        } catch {
            log("server: could not bind \(bindDescription): \(error)")
            stateChanged(.failed(String(describing: error)))
            return
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.isRunning = true
                self?.log("server: listening on \(self?.bindDescription ?? "?")")
                self?.stateChanged(.ready)
            case .failed(let error):
                self?.isRunning = false
                self?.log("server: failed \(error)")
                self?.stateChanged(.failed(String(describing: error)))
            case .cancelled:
                self?.isRunning = false
                self?.stateChanged(.stopped)
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: acceptQueue)
    }

    #if canImport(Network)
    private var advert: ServerDiscovery.Advert?

    /// Mac: the listener itself advertises `_voicehub._tcp` (#96, design
    /// §3); nil stops it. Setting the service again on a running listener
    /// updates its TXT record (`pair=1`). Linux uses `AvahiAdvertiser`.
    func advertise(_ advert: ServerDiscovery.Advert?) {
        guard advert != self.advert else { return }
        self.advert = advert
        listener?.service = advert.map {
            NWListener.Service(name: $0.name, type: ServerDiscovery.serviceType, domain: nil, txtRecord: NWTXTRecord($0.txt))
        }
    }
    #endif

    private var bindDescription: String {
        "\(listenHostOverride ?? boundScope.bindHost ?? "*"):\(port.rawValue)"
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        stateChanged(.stopped)
        acceptQueue.async { [weak self] in
            guard let self else { return }
            let connections = Array(self.activeConnections.values)
            self.activeConnections.removeAll()
            self.reservedBodyBytes.removeAll()
            self.receiveDeadlineGenerations.removeAll()
            self.bodyUploadDeadlines.removeAll()
            self.accessContexts.removeAll()
            for connection in connections { connection.cancel() }
        }
    }

    // MARK: - Connection handling

    static func connectionAdmissionStatus(activeConnections: Int) -> Int? {
        activeConnections >= maximumConcurrentConnections ? 503 : nil
    }

    static func maximumBodyBytes(for path: String) -> Int {
        switch path {
        case "/stt", "/v1/audio/transcriptions": maximumRequestBodyBytes
        case "/tts", "/v1/audio/speech": 1 * 1024 * 1024
        case "/pair": PairingWindow.maximumBodyBytes
        default: 0
        }
    }

    static func bodyAdmissionStatus(reservedBytes: Int, requestedBytes: Int) -> Int? {
        requestedBytes <= maximumInFlightBodyBytes
            - min(reservedBytes, maximumInFlightBodyBytes) ? nil : 503
    }

    /// Accept only localhost or supported numeric addresses, never DNS names.
    /// Origin rejection alone does not cover same-origin GET after rebinding.
    static func validHost(_ value: String?, port: UInt16, scope: ServerBindScope) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let host: String
        let suffix: String
        if value.hasPrefix("[") {
            guard let end = value.firstIndex(of: "]") else { return false }
            host = String(value[value.index(after: value.startIndex)..<end])
            suffix = String(value[value.index(after: end)...])
            guard host.contains(":"), !host.contains("%") else { return false }
        } else {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return false }
            host = String(parts[0])
            suffix = parts.count == 2 ? ":" + parts[1] : ""
        }
        guard suffix == ":\(port)" || (suffix.isEmpty && port == 80) else { return false }
        return host.lowercased() == "localhost" || scope.allows(ClientNetworkKind.classify(host))
    }

    static func browserOriginPreflight(headers: [String: String], path: String = "") -> Response? {
        guard headers["origin"] != nil else { return nil }
        return path.hasPrefix("/v1/")
            ? OpenAIAudio.error("browser requests are not allowed", status: 403)
            : .json(["error": "browser requests are not allowed"], status: 403)
    }

    private func accept(_ conn: NWConnection) {
        // Reject before starting a receive (including /health). Never trust
        // headers such as X-Forwarded-For for the peer identity.
        let ip: String
        switch conn.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let value): ip = value.debugDescription
            case .ipv6(let value): ip = value.debugDescription
            default: ip = "unknown"
            }
        default: ip = "unknown"
        }
        let kind = classifyPeer(ip)
        guard effectiveScope.allows(kind), let kind else {
            // A network whose own switch is off answers at once with
            // `403 network_closed` (#89), so the caller learns what to switch
            // on instead of seeing a reset or a timeout. Nothing is read
            // first: the answer never depends on a key.
            if let closed = bindScope.closedNetwork(for: kind), answerClosedNetwork(conn, ip: ip, network: closed) {
                return
            }
            // A switched-on network that is closed only for lack of keys is
            // logged as such, so the log says what to fix.
            let reason = kind != nil && bindScope.allows(kind) ? "no_remote_key" : "refused_network"
            accessLog.record(clientIP: ip == "unknown" ? "unknown" : ip, kind: kind,
                             method: "-", path: "", status: 403, durationMS: 0, auth: reason)
            conn.cancel()
            return
        }
        let identifier = ObjectIdentifier(conn)
        accessContexts[identifier] = AccessContext(ip: ip, kind: kind, started: Date())
        conn.start(queue: acceptQueue)
        if let status = Self.connectionAdmissionStatus(activeConnections: activeConnections.count) {
            send(conn, Response.json(["error": "server busy"], status: status))
            acceptQueue.asyncAfter(deadline: .now() + Self.requestHeaderTimeoutSeconds) {
                if !Self.canDeliver(conn.state) { conn.cancel() }
            }
            return
        }
        activeConnections[identifier] = conn
        armReceiveDeadline(conn, after: Self.requestHeaderTimeoutSeconds, phase: "headers")
        receiveHead(conn, buffer: Data())
    }

    /// The `403` a caller on a switched-off network gets (#89): which network
    /// is closed and the command that opens it. Fixed bytes, the same on every
    /// route and for every caller (JSONSerialization's key order may vary).
    static func networkClosedResponse(_ network: ClientNetworkKind) -> Response {
        let name = network.rawValue
        let body = #"{"error":"network_closed","network":"\#(name)","hint":"On the server run: voice-hub --yes network \#(name) on"}"#
        return Response(status: 403, contentType: "application/json", body: Data(body.utf8))
    }

    /// Answers a connection from a switched-off network without reading it.
    /// At most `maximumClosedNetworkAnswers` such answers are held at a time
    /// (each keeps its socket for a moment so the answer is not lost to a
    /// reset); beyond that the connection is closed bare, as before #89.
    private func answerClosedNetwork(_ conn: NWConnection, ip: String, network: ClientNetworkKind) -> Bool {
        guard closedNetworkAnswers < Self.maximumClosedNetworkAnswers else { return false }
        closedNetworkAnswers += 1
        acceptQueue.asyncAfter(deadline: .now() + Self.requestHeaderTimeoutSeconds) { [weak self] in
            self?.closedNetworkAnswers -= 1
            // Never ready (see `canDeliver`): the send cannot release it.
            if !Self.canDeliver(conn.state) { conn.cancel() }
        }
        var context = AccessContext(ip: ip, kind: network, started: Date())
        context.auth = "refused_network"
        accessContexts[ObjectIdentifier(conn)] = context
        conn.start(queue: acceptQueue)
        send(conn, Self.networkClosedResponse(network))
        return true
    }

    private func armReceiveDeadline(_ conn: NWConnection, after seconds: TimeInterval, phase: String) {
        let identifier = ObjectIdentifier(conn)
        let generation = (receiveDeadlineGenerations[identifier] ?? 0) &+ 1
        receiveDeadlineGenerations[identifier] = generation
        acceptQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self,
                  self.activeConnections[identifier] != nil,
                  self.receiveDeadlineGenerations[identifier] == generation else { return }
            guard Self.canDeliver(conn.state) else {
                self.log("server: request \(phase) timed out before the connection was ready; closed")
                self.disarmReceiveDeadline(conn)
                self.recordAccess(conn, status: 408)
                self.finish(conn)
                return
            }
            self.log("server: request \(phase) timed out")
            self.send(conn, Response.json(["error": "request timeout"], status: 408))
        }
    }

    /// Only a ready connection can take a response. One that never got there
    /// (measured on 1.6.29: requests to this Mac's own Tailscale address leave
    /// accepted connections in `.preparing` for good) never completes a send,
    /// so waiting for the send to release it would hold its slot and socket
    /// forever; 16 of them answer every later caller "server busy".
    static func canDeliver(_ state: NWConnection.State) -> Bool {
        if case .ready = state { return true }
        return false
    }

    private func disarmReceiveDeadline(_ conn: NWConnection) {
        receiveDeadlineGenerations[ObjectIdentifier(conn)] = nil
        bodyUploadDeadlines[ObjectIdentifier(conn)] = nil
    }

    /// Read only small header chunks until framing and authorization have been
    /// validated. Body-sized receives do not begin until this preflight passes.
    private func receiveHead(_ conn: NWConnection, buffer: Data) {
        let remainingHeader = max(1, Self.maximumRequestHeaderBytes + 4 - buffer.count)
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(4096, remainingHeader)) {
            [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            let identifier = ObjectIdentifier(conn)
            guard self.activeConnections[identifier] != nil,
                  self.receiveDeadlineGenerations[identifier] != nil else { return }
            var buf = buffer
            if let data, !data.isEmpty { buf.append(data) }

            if let (headerEnd, head) = Self.parseHead(buf) {
                if var context = self.accessContexts[identifier] {
                    context.method = head.method
                    context.path = head.path
                    self.accessContexts[identifier] = context
                }
                guard headerEnd <= Self.maximumRequestHeaderBytes else {
                    self.send(conn, Response(
                        status: 400, contentType: "text/plain",
                        body: Data("request headers too large".utf8)))
                    return
                }
                guard Self.validHost(head.headers["host"], port: self.port.rawValue, scope: self.bindScope) else {
                    self.noteAuth(conn, "refused_host")
                    self.send(conn, .json(["error": "unsupported Host"], status: 403))
                    return
                }
                // Re-check the live keys: revoking (or expiring) the last key must
                // close remote access even for connections admitted before the
                // listener was restarted.
                guard let peer = self.accessContexts[identifier]?.kind else {
                    self.send(conn, .json(["error": "forbidden"], status: 403))
                    return
                }
                if peer != .loopback, !self.auth.remoteMayOpen {
                    self.noteAuth(conn, "no_remote_key")
                    self.send(conn, .json(["error": "remote access requires an API key"], status: 403))
                    return
                }
                if let response = Self.browserOriginPreflight(headers: head.headers, path: head.path) {
                    self.noteAuth(conn, "refused_browser")
                    self.send(conn, response)
                    return
                }
                let validation = Self.validatedRequestFraming(
                    contentLengths: head.contentLengths,
                    transferEncodings: head.transferEncodings,
                    malformedHeaders: head.malformed,
                    maximum: Self.maximumBodyBytes(for: head.path))
                if let status = validation.status {
                    let message = status == 413 ? "request too large" : "bad content length"
                    self.send(conn, Response.json(["error": message], status: status))
                    return
                }
                guard let contentLength = validation.length else {
                    self.send(conn, Response.json(["error": "bad content length"], status: 400))
                    return
                }
                // Decided from the headers alone, before any body is read. A
                // refused key that matched (revoked, expired, wrong scope) is
                // logged by name, so the log shows which device still uses it;
                // so is an active key sent from this Mac where none is needed
                // (the caller is then .local, the log still names the key).
                let (decision, keyName) = self.auth.evaluate(head.path, head.headers, peer)
                let caller: APICaller
                switch decision {
                case .allow(let allowed):
                    caller = allowed
                    self.noteAuth(conn, APIAuthorizer.accessLogAuth(for: decision, path: head.path),
                                  keyName: keyName ?? allowed.keyName)
                case .deny:
                    self.noteAuth(conn, APIAuthorizer.accessLogAuth(for: decision, path: head.path),
                                  keyName: keyName)
                    if let response = APIAuthorizer.response(for: decision, path: head.path) {
                        self.send(conn, response)
                    }
                    return
                }
                let knownRoute = (head.method == "POST" && ["/stt", "/tts", "/v1/audio/transcriptions", "/v1/audio/speech",
                                                            "/pair"].contains(head.path))
                    || (head.method == "GET" && (head.path == "/health" || head.path == "/server/info"
                        || head.path == "/v1/models"
                        || head.path == "/v1/audio/voices" || head.path == "/v1/audio/models"
                        || head.path == "/voices" || head.path == "/jobs"
                        || head.path.hasPrefix("/jobs/")))
                if !knownRoute {
                    self.send(conn, Response.json(["error": "not found"], status: 404))
                    return
                }
                // #96: with no code waiting, a pairing attempt is answered
                // before its body is read, the same bytes as a used code.
                if head.path == "/pair", !self.auth.pairingOpen() {
                    self.send(conn, PairingExchange.closedResponse)
                    return
                }
                let reserved = self.reservedBodyBytes.values.reduce(0, +)
                if let status = Self.bodyAdmissionStatus(
                    reservedBytes: reserved, requestedBytes: contentLength) {
                    self.send(conn, Response.json(["error": "server busy"], status: status))
                    return
                }
                self.reservedBodyBytes[identifier] = contentLength
                // Fixed at header admission, never moved by arriving chunks.
                self.bodyUploadDeadlines[identifier] = .now() + self.bodyUploadTimeout(contentLength)
                let initialBody = headerEnd < buf.count
                    ? buf.subdata(in: headerEnd ..< buf.count) : Data()
                self.receiveBody(conn, head: head, caller: caller, expected: contentLength, buffer: initialBody)
                return
            }
            // A caller that connected and hung up without sending a byte is a
            // port probe (Services Hub's health check, every ~2 s): nothing
            // to answer and nothing worth a log line.
            if buf.isEmpty && (error != nil || isComplete) {
                self.disarmReceiveDeadline(conn)
                self.accessContexts[identifier] = nil
                self.finish(conn)
                return
            }
            if buf.count > Self.maximumRequestHeaderBytes || error != nil || isComplete {
                self.send(conn, Response.json(["error": "bad request"], status: 400))
                return
            }
            self.receiveHead(conn, buffer: buf)
        }
    }

    private func receiveBody(_ conn: NWConnection, head: Head, caller: APICaller, expected: Int, buffer: Data) {
        let uploadDeadline = bodyUploadDeadlines[ObjectIdentifier(conn)]
        if let uploadDeadline, DispatchTime.now() >= uploadDeadline {
            send(conn, .json(["error": "request timeout"], status: 408))
            return
        }
        if buffer.count >= expected {
            disarmReceiveDeadline(conn)
            let body = buffer.prefix(expected)
            let request = Request(method: head.method, path: head.path,
                                  query: head.query, headers: head.headers, body: Data(body),
                                  caller: caller)
            var answered = false
            handler(request) { [weak self] response in
                guard let self else { conn.cancel(); return }
                self.acceptQueue.async {
                    guard !answered else { return }
                    answered = true
                    self.send(conn, response)
                }
            }
            return
        }
        let remaining = expected - buffer.count
        let remainingUploadTime = uploadDeadline.map {
            max(0, (Double($0.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1_000_000_000)
        } ?? Self.requestBodyProgressTimeoutSeconds
        armReceiveDeadline(conn, after: min(Self.requestBodyProgressTimeoutSeconds, remainingUploadTime),
                           phase: "body upload")
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(1 << 20, remaining)) {
            [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            let identifier = ObjectIdentifier(conn)
            guard self.activeConnections[identifier] != nil,
                  self.receiveDeadlineGenerations[identifier] != nil else { return }
            var body = buffer
            if let data, !data.isEmpty { body.append(data) }
            if error != nil || (isComplete && body.count < expected) {
                self.send(conn, Response.json(["error": "bad request"], status: 400))
                return
            }
            self.receiveBody(conn, head: head, caller: caller, expected: expected, buffer: body)
        }
    }

    struct Head {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let contentLengths: [String]
        let transferEncodings: [String]
        let malformed: Bool
    }

    static func validatedRequestFraming(
        contentLengths: [String], transferEncodings: [String],
        malformedHeaders: Bool = false, maximum: Int
    ) -> ContentLengthValidation {
        guard !malformedHeaders, transferEncodings.isEmpty else {
            return ContentLengthValidation(length: nil, status: 400)
        }
        return validatedContentLength(contentLengths, maximum: maximum)
    }

    static func validatedContentLength(_ values: [String], maximum: Int) -> ContentLengthValidation {
        guard values.count <= 1 else {
            return ContentLengthValidation(length: nil, status: 400)
        }
        guard let raw = values.first else {
            return ContentLengthValidation(length: 0, status: nil)
        }
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            return ContentLengthValidation(length: nil, status: 400)
        }
        var length = 0
        for byte in bytes {
            let digit = Int(byte - 48)
            if length > maximum / 10 || (length == maximum / 10 && digit > maximum % 10) {
                return ContentLengthValidation(length: nil, status: 413)
            }
            length = length * 10 + digit
        }
        return ContentLengthValidation(length: length, status: nil)
    }

    /// Returns (byte offset where the body starts, parsed head) once the full
    /// header block (terminated by CRLFCRLF) has arrived; nil until then.
    static func parseHead(_ buf: Data) -> (Int, Head)? {
        let separator = Data([13, 10, 13, 10])
        guard let range = buf.range(of: separator) else { return nil }
        let headerEnd = range.upperBound
        let headerData = buf.subdata(in: 0 ..< range.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }

        var lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var malformed = parts.count != 3 || parts.last != "HTTP/1.1"
        let method = String(parts[0])
        let rawPath = String(parts[1])

        var path = rawPath
        var query: [String: String] = [:]
        if let qIdx = rawPath.firstIndex(of: "?") {
            path = String(rawPath[rawPath.startIndex ..< qIdx])
            let queryString = String(rawPath[rawPath.index(after: qIdx)...])
            for pair in queryString.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let first = kv.first, !first.isEmpty else { malformed = true; continue }
                guard let key = String(kv[0]).removingPercentEncoding, !key.isEmpty,
                      let value = (kv.count > 1 ? String(kv[1]) : "").removingPercentEncoding
                else { malformed = true; continue }
                query[key] = value
            }
        }

        lines.removeFirst()
        var headers: [String: String] = [:]
        var contentLengths: [String] = []
        var transferEncodings: [String] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else {
                malformed = true
                continue
            }
            let key = line[line.startIndex ..< colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let stringValue = String(value)
            if key.isEmpty || key.contains(" ") || key.contains("\t") || headers[key] != nil {
                malformed = true
            }
            if key == "content-length" { contentLengths.append(stringValue) }
            if key == "transfer-encoding" { transferEncodings.append(stringValue) }
            headers[key] = stringValue
        }
        return (headerEnd, Head(
            method: method, path: path, query: query,
            headers: headers, contentLengths: contentLengths,
            transferEncodings: transferEncodings, malformed: malformed
        ))
    }

    private func send(_ conn: NWConnection, _ response: Response) {
        disarmReceiveDeadline(conn)
        recordAccess(conn, status: response.status)
        var header = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        header += "Content-Type: \(response.contentType)\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Connection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(response.body)
        conn.send(content: out, completion: .contentProcessed { [weak self] error in
            // A non-nil error here usually means the caller already hung up (HTTP
            // timeout) before we finished — log it so a slow sync job that lost
            // its delivery is never silent. The result still lives in JobManager.
            if let error { self?.log("server: send failed (client gone?): \(error)") }
            if let self { self.finish(conn) } else { conn.cancel() }
        })
    }

    private func recordAccess(_ conn: NWConnection, status: Int) {
        if let context = accessContexts.removeValue(forKey: ObjectIdentifier(conn)) {
            accessLog.record(clientIP: context.ip, kind: context.kind, method: context.method,
                path: context.path, status: status,
                durationMS: Int(Date().timeIntervalSince(context.started) * 1000),
                keyName: context.keyName, auth: context.auth)
        }
    }

    /// How this request was let in or why it was refused, for the access log.
    private func noteAuth(_ conn: NWConnection, _ auth: String, keyName: String? = nil) {
        let identifier = ObjectIdentifier(conn)
        accessContexts[identifier]?.auth = auth
        accessContexts[identifier]?.keyName = keyName
    }

    private func finish(_ conn: NWConnection) {
        acceptQueue.async { [weak self] in
            self?.activeConnections[ObjectIdentifier(conn)] = nil
            self?.reservedBodyBytes[ObjectIdentifier(conn)] = nil
            self?.receiveDeadlineGenerations[ObjectIdentifier(conn)] = nil
            self?.bodyUploadDeadlines[ObjectIdentifier(conn)] = nil
            conn.cancel()
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 405: return "Method Not Allowed"
        case 429: return "Too Many Requests"
        case 408: return "Request Timeout"
        case 404: return "Not Found"
        case 413: return "Content Too Large"
        case 425: return "Too Early"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return status < 400 ? "OK" : "Error"
        }
    }
}

#if canImport(Darwin)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// The local control channel's transport: a Unix domain socket that only the
// user running Voice Hub can reach. It is never a TCP listener, so nothing on
// the network or in a browser can connect to it (vh-agent-cli spec §2).

/// One accepted request, after the peer-UID check and the body read.
public struct ControlIncoming: Sendable {
    public let request: ControlRequest
    public let body: Data
    public let peerUID: uid_t

    public init(request: ControlRequest, body: Data, peerUID: uid_t) {
        self.request = request
        self.body = body
        self.peerUID = peerUID
    }
}

public enum ControlServerError: Error, Equatable {
    case pathTooLong
    case unsafePath(String)
    case alreadyRunning
    case system(String, Int32)
}

extension ControlServerError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .pathTooLong:
            return "the socket path is longer than \(ControlEndpoint.maximumPathBytes) bytes"
        case .unsafePath(let reason):
            return "unsafe socket location: \(reason)"
        case .alreadyRunning:
            return "another Voice Hub already owns the control socket"
        case .system(let call, let code):
            return code == 0 ? call : "\(call) failed: \(String(cString: strerror(code))) (errno \(code))"
        }
    }
}

/// The app side: listens on the socket and hands each request to `handler`
/// on a background queue together with its `ControlReplier`.
///
/// Per connection, in this order: the peer must be the same user (else
/// `forbidden`, handler not called); the first line is read with a header
/// timeout and a 1 MiB cap; an HTTP request line gets a plain HTTP 403 (a
/// browser or proxy never reaches a handler); the JSON request is validated
/// (UTF-8, at most `JSONValue.maximumNestingDepth` levels deep, checked
/// before any decoder runs; `v` 1, a command, no top-level `origin`, a sane
/// `body_bytes`); the body is read with a progress timeout; only then is the
/// handler called.
public final class ControlServer {
    public typealias Handler = (ControlIncoming, ControlReplier) -> Void

    /// Timeouts and caps. Internal so tests can shorten the timeouts and
    /// pretend the peer is another user.
    struct Limits {
        var headerTimeout: TimeInterval = 5
        var bodyProgressTimeout: TimeInterval = 5
        /// A reply send that makes no progress for this long fails (the client
        /// stopped reading), so a stuck client cannot pin a thread forever.
        var sendTimeout: TimeInterval = 30
        var maximumConnections = 16
        var allowedPeerUID: uid_t = geteuid()
    }

    /// A full backlog makes a Unix-socket connect fail with ECONNREFUSED, the
    /// same error as "nothing listens", so keep it as deep as the system
    /// allows: a burst of agent commands must not read as "not running".
    static let listenBacklog: Int32 = SOMAXCONN
    static let httpForbidden = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)

    public let path: String
    let limits: Limits
    private let log: (String) -> Void
    private let handler: Handler
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var socketIdentity: (device: dev_t, inode: ino_t)?
    /// The exclusive lock on the owner lock file (`lockPath(forSocket:)`),
    /// held from before the stale-socket check until `stop()`; -1 while not
    /// running.
    private var lockFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "voicehub.control.accept")
    private let connectionQueue = DispatchQueue(label: "voicehub.control.connections", attributes: .concurrent)
    private let slots: ConnectionSlots

    public convenience init(socketPath: String, log: @escaping (String) -> Void = { _ in },
                            handler: @escaping Handler) {
        self.init(socketPath: socketPath, limits: Limits(), log: log, handler: handler)
    }

    init(socketPath: String, limits: Limits, log: @escaping (String) -> Void = { _ in },
         handler: @escaping Handler) {
        self.path = socketPath
        self.limits = limits
        self.log = log
        self.handler = handler
        self.slots = ConnectionSlots(maximum: limits.maximumConnections)
    }

    deinit { stop() }

    /// Number of connections being served right now (tests).
    var activeConnections: Int { slots.active }

    /// Starts listening. Two instances starting at once cannot both win, and
    /// neither can delete the other's socket: the whole check, unlink, bind
    /// and listen sequence runs under an exclusive lock on the owner lock
    /// file next to the socket, which the server keeps until `stop()`.
    /// Whoever cannot take the lock gets `.alreadyRunning`.
    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard source == nil else { return }
        guard ControlEndpoint.fits(path) else { throw ControlServerError.pathTooLong }
        try Self.prepareDirectory((path as NSString).deletingLastPathComponent)
        let ownerLock = try Self.acquireOwnerLock(at: Self.lockPath(forSocket: path))
        let fd: Int32
        let identity: (device: dev_t, inode: ino_t)
        do {
            try Self.removeStaleSocket(at: path)
            (fd, identity) = try Self.listeningSocket(at: path)
        } catch {
            Posix.close(ownerLock)
            throw error
        }
        lockFD = ownerLock
        socketIdentity = identity
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { Posix.close(fd) }
        self.source = source
        source.resume()
        log("control: listening")
    }

    /// Stops accepting. Connections already being served finish on their own.
    /// Removes the socket file only if it is still the one this server made.
    public func stop() {
        lock.lock()
        let source = self.source
        let identity = socketIdentity
        let ownerLock = lockFD
        self.source = nil
        socketIdentity = nil
        lockFD = -1
        lock.unlock()
        guard let source else { return }
        source.cancel()
        var info = stat()
        if let identity, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
           info.st_dev == identity.device, info.st_ino == identity.inode {
            unlink(path)
        }
        // Released only after the socket file is gone, so the next owner
        // never sees this server's socket. The lock file itself stays:
        // deleting it would let two instances lock two different files.
        if ownerLock >= 0 { Posix.close(ownerLock) }
        log("control: stopped")
    }

    // MARK: Policy (pure)

    /// Only the user running Voice Hub may use its control channel.
    static func peerAllowed(peerUID: uid_t, serverUID: uid_t) -> Bool {
        peerUID == serverUID
    }

    /// `^[A-Z]+ \S+ HTTP/1\.[01]`: an HTTP request line (a browser, curl or a
    /// proxy pointed at the socket).
    static func looksLikeHTTP(_ line: Data) -> Bool {
        let bytes = [UInt8](line)
        var index = 0
        while index < bytes.count, bytes[index] >= 0x41, bytes[index] <= 0x5A { index += 1 }
        guard index > 0, index < bytes.count, bytes[index] == 0x20 else { return false }
        index += 1
        let targetStart = index
        let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D]
        while index < bytes.count, !whitespace.contains(bytes[index]) { index += 1 }
        guard index > targetStart, index < bytes.count, bytes[index] == 0x20 else { return false }
        index += 1
        let version = Array("HTTP/1.".utf8)
        guard bytes.count > index + version.count,
              Array(bytes[index ..< index + version.count]) == version else { return false }
        let minor = bytes[index + version.count]
        return minor == 0x30 || minor == 0x31
    }

    /// Validates one request line. The error result echoes the request id
    /// when one could be read.
    static func parseRequest(_ line: Data) -> Result<ControlRequest, ControlError> {
        // The byte scan runs before any decoder: a deeply nested line would
        // otherwise overflow this connection thread's stack.
        switch JSONValue.checkNesting(line) {
        case .ok: break
        case .tooDeep:
            return .failure(ControlError(.badRequest,
                                         "The request nests more than \(JSONValue.maximumNestingDepth) levels deep."))
        case .notUTF8:
            return .failure(ControlError(.badRequest, "The request is not UTF-8 JSON."))
        }
        guard let value = try? JSONValue.decode(line), let object = value.objectValue else {
            return .failure(ControlError(.badRequest, "The request is not a JSON object."))
        }
        if object["origin"] != nil {
            return .failure(ControlError(.forbidden, "Requests from web pages are not accepted on the control channel."))
        }
        guard let request = try? ControlWire.decodeRequest(line) else {
            return .failure(ControlError(.badRequest, "The request needs v and cmd, with the right types."))
        }
        guard request.v == ControlProtocol.version else {
            return .failure(ControlError(.badRequest,
                                         "This Voice Hub speaks control protocol \(ControlProtocol.version), not \(request.v).",
                                         hint: "Use the voice-hub command that came with this app."))
        }
        guard !request.cmd.isEmpty else {
            return .failure(ControlError(.badRequest, "The request has no command."))
        }
        guard (0 ... ControlProtocol.maximumBodyBytes).contains(request.bodyBytes) else {
            return .failure(ControlError(.badRequest,
                                         "body_bytes must be between 0 and \(ControlProtocol.maximumBodyBytes)."))
        }
        return .success(request)
    }

    // MARK: Socket setup

    /// The socket folder: created 0700 when missing; refused when it is a
    /// symlink, not a folder, or not owned by this user. The standard
    /// `control` folder (and any folder created here) is tightened to 0700;
    /// another existing folder (a `VOICEHUB_CONTROL_SOCKET` override) keeps its
    /// mode but must not be writable by group or others.
    static func prepareDirectory(_ directory: String) throws {
        guard !directory.isEmpty else { throw ControlServerError.unsafePath("the socket path has no folder") }
        var info = stat()
        var created = false
        if lstat(directory, &info) != 0 {
            guard errno == ENOENT else { throw ControlServerError.system("lstat \(directory)", errno) }
            let parent = (directory as NSString).deletingLastPathComponent
            do {
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            } catch {
                throw ControlServerError.system("could not create \(parent): \(error.localizedDescription)", 0)
            }
            if mkdir(directory, 0o700) == 0 {
                created = true
            } else if errno != EEXIST {
                throw ControlServerError.system("mkdir \(directory)", errno)
            }
            guard lstat(directory, &info) == 0 else { throw ControlServerError.system("lstat \(directory)", errno) }
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: throw ControlServerError.unsafePath("\(directory) is a symbolic link")
        default: throw ControlServerError.unsafePath("\(directory) is not a folder")
        }
        guard info.st_uid == geteuid() else {
            throw ControlServerError.unsafePath("\(directory) belongs to another user")
        }
        let mode = info.st_mode & 0o777
        if created || (directory as NSString).lastPathComponent == ControlEndpoint.socketDirectoryName {
            if mode != 0o700, chmod(directory, 0o700) != 0 {
                throw ControlServerError.system("chmod \(directory)", errno)
            }
        } else if mode & 0o022 != 0 {
            throw ControlServerError.unsafePath("\(directory) can be changed by other users")
        }
    }

    /// The owner lock sits next to the socket, in the same private folder:
    /// `voicehub.sock` → `voicehub.sock.lock`.
    static func lockPath(forSocket path: String) -> String { path + ".lock" }

    /// Opens (creating if needed) and exclusively locks the owner lock file.
    /// A lock held by another server, in this process or another, means a
    /// Voice Hub owns or is taking the socket: `.alreadyRunning`. The lock is
    /// on the open file, so it ends when the descriptor is closed or the
    /// process dies; close-on-exec keeps spawned helpers from inheriting it.
    static func acquireOwnerLock(at lockPath: String) throws -> Int32 {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP { throw ControlServerError.unsafePath("\(lockPath) is a symbolic link") }
            throw ControlServerError.system("open \(lockPath)", code)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            Posix.close(fd)
            throw ControlServerError.system("fstat \(lockPath)", code)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            Posix.close(fd)
            throw ControlServerError.unsafePath("\(lockPath) is not a lock file of this user")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Posix.close(fd)
            if code == EWOULDBLOCK { throw ControlServerError.alreadyRunning }
            throw ControlServerError.system("flock \(lockPath)", code)
        }
        return fd
    }

    /// A socket file left by a crashed app is removed; one a live app answers
    /// on is never taken over; anything that is not our socket is refused.
    /// Called with the owner lock held, so no lock-taking instance can be
    /// binding the same path meanwhile; the probe still covers an older build
    /// that predates the lock.
    static func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw ControlServerError.system("lstat \(path)", errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK else {
            throw ControlServerError.unsafePath("\(path) exists and is not a socket")
        }
        guard info.st_uid == geteuid() else {
            throw ControlServerError.unsafePath("\(path) belongs to another user")
        }
        // A refused connect means nobody listens. Probe a few times so a live
        // app whose backlog is momentarily full is not mistaken for a stale one.
        for attempt in 0 ..< 3 {
            let outcome = probe(path)
            switch outcome {
            case 0: throw ControlServerError.alreadyRunning
            case ENOENT: return
            case ECONNREFUSED:
                if attempt < 2 { usleep(50_000); continue }
            default: throw ControlServerError.system("connect \(path)", outcome)
            }
        }
        if unlink(path) != 0, errno != ENOENT { throw ControlServerError.system("unlink \(path)", errno) }
    }

    /// 0 when something accepts a connection at `path`, else the connect errno.
    private static func probe(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, Posix.streamType, 0)
        guard fd >= 0 else { return errno }
        defer { Posix.close(fd) }
        SocketIO.prepare(fd)
        let result = SocketIO.withAddress(path) { connect(fd, $0, $1) } ?? -1
        return result == 0 ? 0 : errno
    }

    private static func listeningSocket(at path: String) throws -> (Int32, (device: dev_t, inode: ino_t)) {
        let fd = socket(AF_UNIX, Posix.streamType, 0)
        guard fd >= 0 else { throw ControlServerError.system("socket", errno) }
        SocketIO.prepare(fd)
        guard let bound = SocketIO.withAddress(path, { bind(fd, $0, $1) }) else {
            Posix.close(fd)
            throw ControlServerError.pathTooLong
        }
        if bound != 0 {
            let code = errno
            Posix.close(fd)
            // Something created the path after the stale check (an older
            // build without the owner lock): never take it over.
            if code == EADDRINUSE || code == EEXIST { throw ControlServerError.alreadyRunning }
            throw ControlServerError.system("bind \(path)", code)
        }
        func fail(_ call: String) -> ControlServerError {
            let code = errno
            Posix.close(fd)
            unlink(path)
            return .system(call, code)
        }
        guard chmod(path, 0o600) == 0 else { throw fail("chmod \(path)") }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw fail("lstat \(path)") }
        guard listen(fd, listenBacklog) == 0 else { throw fail("listen") }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw fail("fcntl") }
        return (fd, (info.st_dev, info.st_ino))
    }

    // MARK: Accepting

    private func acceptPending(on listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                switch errno {
                case EINTR, ECONNABORTED: continue
                case EAGAIN: return
                default:
                    // Out of descriptors (or worse): back off instead of spinning
                    // on a connection that stays pending.
                    log("control: accept failed (errno \(errno)); pausing")
                    pauseAccepting()
                    return
                }
            }
            SocketIO.prepare(client)
            SocketIO.setBlocking(client)
            SocketIO.setTimeout(client, SO_SNDTIMEO, limits.sendTimeout)
            guard slots.acquire() else {
                log("control: too many connections; refused one")
                let busy = ControlError(.busy, "Voice Hub is answering too many control requests. Try again in a moment.")
                _ = SocketIO.sendAll(client, ControlWire.line(ControlResult(id: "", ok: false, error: busy)))
                SocketIO.shutdownAndClose(client)
                continue
            }
            let connection = ControlConnection(fd: client, slots: slots, log: log)
            connectionQueue.async { [weak self] in
                guard let self else { connection.close(); return }
                self.serve(connection)
            }
        }
    }

    private func pauseAccepting() {
        lock.lock(); let source = self.source; lock.unlock()
        guard let source else { return }
        source.suspend()
        acceptQueue.asyncAfter(deadline: .now() + 0.5) { source.resume() }
    }

    // MARK: Serving one connection

    private func serve(_ connection: ControlConnection) {
        guard let peerUID = Posix.peerUID(connection.fd) else {
            log("control: could not identify a client (errno \(errno)); closed")
            connection.close()
            return
        }
        guard Self.peerAllowed(peerUID: peerUID, serverUID: limits.allowedPeerUID) else {
            log("control: refused a client run by another user (uid \(peerUID))")
            connection.reject(ControlError(.forbidden,
                                           "Voice Hub only takes control requests from the user running it, not another user."))
            return
        }

        let line: Data
        let rest: Data
        switch connection.readLine(timeout: limits.headerTimeout, maximum: ControlProtocol.maximumLineBytes) {
        case .line(let first, let remainder):
            line = first
            rest = remainder
        case .tooLong(let partial):
            if Self.looksLikeHTTP(partial) {
                log("control: refused an HTTP request")
                connection.writeAndClose(Self.httpForbidden)
            } else {
                log("control: refused a request line over \(ControlProtocol.maximumLineBytes) bytes")
                connection.reject(ControlError(.badRequest, "The request line is longer than 1 MiB."))
            }
            return
        case .timeout:
            log("control: a client sent no request in time; closed")
            connection.reject(ControlError(.timeout, "Timed out waiting for the request."))
            return
        case .closed:
            connection.close()
            return
        }

        if Self.looksLikeHTTP(line) {
            log("control: refused an HTTP request")
            connection.writeAndClose(Self.httpForbidden)
            return
        }
        let request: ControlRequest
        switch Self.parseRequest(line) {
        case .success(let parsed):
            request = parsed
        case .failure(let error):
            log("control: refused a request (\(error.code.rawValue))")
            let id = (try? JSONValue.decode(line))?["id"]?.stringValue ?? ""
            connection.reject(error, requestID: id)
            return
        }
        guard rest.count <= request.bodyBytes else {
            log("control: refused a request with more data than body_bytes")
            connection.reject(ControlError(.badRequest, "More data arrived than body_bytes announced."),
                              requestID: request.id)
            return
        }
        guard connection.reserveBody(request.bodyBytes) else {
            log("control: \(request.cmd) refused, request bodies in progress use the whole budget")
            connection.reject(ControlError(.busy, "Voice Hub is already receiving as much audio as it holds at once. Try again shortly."),
                              requestID: request.id)
            return
        }
        let body: Data
        switch connection.readBody(count: request.bodyBytes, initial: rest,
                                   progressTimeout: limits.bodyProgressTimeout) {
        case .complete(let complete):
            body = complete
        case .timeout:
            log("control: \(request.cmd) body stalled; closed")
            connection.reject(ControlError(.timeout, "Timed out waiting for the request body."), requestID: request.id)
            return
        case .closed:
            connection.close()
            return
        }

        connection.command = request.cmd
        let replier = ControlReplier(requestID: request.id,
                                     write: { [connection] data in connection.write(data) },
                                     close: { [connection] in connection.close() })
        handler(ControlIncoming(request: request, body: body, peerUID: peerUID), replier)
    }
}

/// Counts the connections being served against the cap, and the request
/// bodies they hold against one shared budget (like the HTTP listener's), so
/// sixteen maximum-size uploads cannot all sit in memory at once.
final class ConnectionSlots: @unchecked Sendable {
    private let lock = NSLock()
    private let maximum: Int
    private let maximumBodyBytes: Int
    private var count = 0
    private var bodyBytes = 0

    init(maximum: Int, maximumBodyBytes: Int = ControlProtocol.maximumBodyBytes) {
        self.maximum = max(1, maximum)
        self.maximumBodyBytes = maximumBodyBytes
    }

    var active: Int { lock.lock(); defer { lock.unlock() }; return count }

    /// Reserves `bytes` of the shared body budget; false when it would overflow.
    func reserveBody(_ bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard bytes <= maximumBodyBytes - min(bodyBytes, maximumBodyBytes) else { return false }
        bodyBytes += bytes
        return true
    }

    func releaseBody(_ bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        bodyBytes = max(0, bodyBytes - bytes)
    }

    func acquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard count < maximum else { return false }
        count += 1
        return true
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        count = max(0, count - 1)
    }
}

/// One accepted client. Reads happen on the connection queue before the
/// handler runs; replies go through a serial writer queue so they stay in
/// order, and the descriptor is closed exactly once.
final class ControlConnection: @unchecked Sendable {
    enum LineOutcome { case line(Data, rest: Data), tooLong(Data), timeout, closed }
    enum BodyOutcome { case complete(Data), timeout, closed }

    let fd: Int32
    /// The command being served, for the no-reply diagnostic.
    var command: String?
    private let slots: ConnectionSlots
    private let log: (String) -> Void
    private let lock = NSLock()
    private var isClosed = false
    private var writeFailed = false
    private var reservedBodyBytes = 0
    private let writer = DispatchQueue(label: "voicehub.control.writer")
    private var chunk = [UInt8](repeating: 0, count: 256 * 1024)

    init(fd: Int32, slots: ConnectionSlots, log: @escaping (String) -> Void) {
        self.fd = fd
        self.slots = slots
        self.log = log
    }

    deinit {
        // A handler that dropped its replier without answering: close, so the
        // client sees the connection end instead of waiting forever.
        guard !isClosed else { return }
        if let command { log("control: \(command) ended without a reply") }
        SocketIO.shutdownAndClose(fd)
        slots.releaseBody(reservedBodyBytes)
        slots.release()
    }

    /// Holds `bytes` of the server's shared body budget until this connection closes.
    func reserveBody(_ bytes: Int) -> Bool {
        guard bytes > 0 else { return true }
        guard slots.reserveBody(bytes) else { return false }
        lock.lock(); reservedBodyBytes += bytes; lock.unlock()
        return true
    }

    // MARK: Writing

    /// Sends all of `data`. Off the main thread it waits for the send and
    /// reports whether the client is still there. On the main thread it never
    /// blocks: the send is queued and the answer is what is known so far.
    func write(_ data: Data) -> Bool {
        if Thread.isMainThread {
            writer.async { _ = self.performWrite(data) }
            lock.lock(); defer { lock.unlock() }
            return !isClosed && !writeFailed
        }
        return writer.sync { performWrite(data) }
    }

    /// Shuts down and closes the descriptor once, after any queued writes.
    func close() {
        writer.async { self.performClose() }
    }

    func writeAndClose(_ data: Data) {
        _ = write(data)
        close()
    }

    /// Answers with an error result (no handler involved) and closes.
    func reject(_ error: ControlError, requestID: String = "") {
        writeAndClose(ControlWire.line(ControlResult(id: requestID, ok: false, error: error)))
    }

    private func performWrite(_ data: Data) -> Bool {
        lock.lock()
        let usable = !isClosed && !writeFailed
        lock.unlock()
        guard usable else { return false }
        let sent = SocketIO.sendAll(fd, data)
        if !sent {
            lock.lock(); writeFailed = true; lock.unlock()
        }
        return sent
    }

    private func performClose() {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        let reserved = reservedBodyBytes
        reservedBodyBytes = 0
        lock.unlock()
        SocketIO.shutdownAndClose(fd)
        slots.releaseBody(reserved)
        slots.release()
    }

    // MARK: Reading

    enum Receive { case data, retry, timeout, closed }

    /// Waits up to `seconds` for data, then reads at most `maximum` bytes.
    private func receive(into buffer: inout Data, maximum: Int, waitingAtMost seconds: TimeInterval) -> Receive {
        guard seconds > 0 else { return .timeout }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(min(Double(Int32.max), (seconds * 1000).rounded(.up)))
        let ready = poll(&descriptor, 1, milliseconds)
        if ready == 0 { return .timeout }
        if ready < 0 { return errno == EINTR ? .retry : .closed }
        let wanted = min(maximum, chunk.count)
        let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, wanted, 0) }
        if count > 0 {
            chunk.withUnsafeBytes { buffer.append($0.bindMemory(to: UInt8.self).baseAddress!, count: count) }
            return .data
        }
        if count == 0 { return .closed }
        return errno == EINTR || errno == EAGAIN ? .retry : .closed
    }

    /// Reads up to the first newline within `timeout` overall. Bytes after the
    /// newline are the start of the body.
    func readLine(timeout: TimeInterval, maximum: Int) -> LineOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var scanned = 0
        while true {
            if let newline = buffer[scanned...].firstIndex(of: 10) {
                guard newline <= maximum else { return .tooLong(Data(buffer[..<newline])) }
                return .line(Data(buffer[..<newline]), rest: Data(buffer[(newline + 1)...]))
            }
            if buffer.count > maximum { return .tooLong(buffer) }
            scanned = buffer.count
            switch receive(into: &buffer, maximum: chunk.count, waitingAtMost: deadline.timeIntervalSinceNow) {
            case .data, .retry: continue
            case .timeout: return .timeout
            case .closed: return .closed
            }
        }
    }

    /// Reads exactly `count` body bytes; each read must arrive within
    /// `progressTimeout` of the previous one.
    func readBody(count: Int, initial: Data, progressTimeout: TimeInterval) -> BodyOutcome {
        var body = initial
        body.reserveCapacity(min(count, 64 << 20))
        while body.count < count {
            switch receive(into: &body, maximum: count - body.count, waitingAtMost: progressTimeout) {
            case .data, .retry: continue
            case .timeout: return .timeout
            case .closed: return .closed
            }
        }
        return .complete(body)
    }
}

/// The CLI side: one connection per request.
public final class ControlClient: ControlTransport {
    public let path: String

    public init(socketPath: String) {
        self.path = socketPath
    }

    public func send(_ request: ControlRequest, body: Data?, timeout: TimeInterval?,
                     onEvent: (ControlEvent) -> Void) throws -> ControlReply {
        guard ControlEndpoint.fits(path) else { throw ControlError.notRunning() }
        let fd = try Self.connectedSocket(path: path, timeout: timeout)
        defer { Posix.close(fd) }

        var outgoing = request
        outgoing.bodyBytes = body?.count ?? 0
        var payload = ControlWire.line(outgoing)
        if let body { payload.append(body) }
        // If the app answered early (busy, forbidden) and closed, the send
        // fails; its answer is still waiting to be read.
        _ = SocketIO.sendAll(fd, payload)

        let reader = ClientReader(fd: fd, timeout: timeout)
        while true {
            guard let line = try reader.line(maximum: ControlProtocol.maximumLineBytes) else {
                throw ControlError(.protocolError, "Voice Hub closed the connection before answering.")
            }
            let frame: ControlServerFrame
            do {
                frame = try ControlWire.decodeServerLine(line)
            } catch let error as ControlError {
                throw error
            } catch {
                throw ControlError(.protocolError, "Voice Hub sent an answer this command could not read.")
            }
            switch frame {
            case .event(let event):
                onEvent(event)
            case .result(let result):
                guard (0 ... ControlProtocol.maximumBodyBytes).contains(result.bodyBytes) else {
                    throw ControlError(.protocolError, "Voice Hub announced an answer of an impossible size.")
                }
                let data = try reader.bytes(result.bodyBytes)
                guard result.ok else {
                    throw result.error ?? ControlError(.failed, "Voice Hub reported a failure without details.")
                }
                do {
                    let decoded = try result.decodedResult(body: data)
                    return ControlReply(result: decoded.result, body: decoded.body)
                } catch {
                    throw ControlError(.protocolError, "Voice Hub sent a large answer this command could not read.")
                }
            }
        }
    }

    /// Pauses between connect attempts that were refused (about 0.3 s in all).
    /// A running app whose listen backlog is momentarily full refuses exactly
    /// like a socket file nobody listens on; only a refusal that lasts means
    /// Voice Hub is not running.
    static let refusedRetryDelays: [useconds_t] = [5_000, 10_000, 20_000, 40_000, 80_000, 160_000]

    /// A connected socket with the timeouts applied. Every attempt uses a new
    /// socket: a descriptor whose connect failed is not reusable.
    static func connectedSocket(path: String, timeout: TimeInterval?) throws -> Int32 {
        var retries = refusedRetryDelays[...]
        while true {
            let fd = socket(AF_UNIX, Posix.streamType, 0)
            guard fd >= 0 else {
                throw ControlError(.failed, "Could not open a local socket: \(String(cString: strerror(errno))).")
            }
            SocketIO.prepare(fd)
            if let timeout {
                SocketIO.setTimeout(fd, SO_RCVTIMEO, timeout)
                SocketIO.setTimeout(fd, SO_SNDTIMEO, timeout)
            }
            guard let connected = SocketIO.withAddress(path, { connect(fd, $0, $1) }) else {
                Posix.close(fd)
                throw ControlError.notRunning()
            }
            if connected == 0 { return fd }
            let code = errno
            Posix.close(fd)
            if code == ECONNREFUSED, let delay = retries.popFirst() {
                usleep(delay)
                continue
            }
            throw connectError(code)
        }
    }

    static func connectError(_ code: Int32) -> ControlError {
        switch code {
        case ENOENT, ECONNREFUSED, ENOTSOCK, ENOTDIR, ENAMETOOLONG:
            return ControlError.notRunning()
        case EACCES, EPERM:
            return ControlError(.forbidden, "This user may not use Voice Hub's control channel.",
                                hint: "Run the command as the user who runs Voice Hub.")
        default:
            return ControlError(.failed, "Could not reach Voice Hub: \(String(cString: strerror(code))).")
        }
    }
}

/// Buffered reads for the client, honouring SO_RCVTIMEO.
final class ClientReader {
    private let fd: Int32
    private let timeout: TimeInterval?
    private var buffer = Data()
    private var chunk = [UInt8](repeating: 0, count: 256 * 1024)

    init(fd: Int32, timeout: TimeInterval?) {
        self.fd = fd
        self.timeout = timeout
    }

    /// Appends what one read returns; false at the end of the stream.
    private func fill(maximum: Int) throws -> Bool {
        while true {
            let wanted = min(maximum, chunk.count)
            let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, wanted, 0) }
            if count > 0 {
                chunk.withUnsafeBytes { buffer.append($0.bindMemory(to: UInt8.self).baseAddress!, count: count) }
                return true
            }
            if count == 0 { return false }
            switch errno {
            case EINTR: continue
            case EAGAIN:
                let seconds = timeout.map { String(format: "%g", $0) } ?? "?"
                throw ControlError(.timeout, "Voice Hub did not answer within \(seconds) seconds.")
            default: return false
            }
        }
    }

    /// The next newline-terminated line, or nil when the stream ends first.
    func line(maximum: Int) throws -> Data? {
        var scanned = 0
        while true {
            if let newline = buffer[(buffer.startIndex + scanned)...].firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex ..< newline])
                buffer = Data(buffer[(newline + 1)...])
                guard line.count <= maximum else {
                    throw ControlError(.protocolError, "Voice Hub sent a line longer than 1 MiB.")
                }
                return line
            }
            if buffer.count > maximum {
                throw ControlError(.protocolError, "Voice Hub sent a line longer than 1 MiB.")
            }
            scanned = buffer.count
            guard try fill(maximum: chunk.count) else { return nil }
        }
    }

    /// Exactly `count` bytes (the result body).
    func bytes(_ count: Int) throws -> Data {
        if buffer.count < count { buffer.reserveCapacity(count) }
        while buffer.count < count {
            guard try fill(maximum: count - buffer.count) else {
                throw ControlError(.protocolError, "Voice Hub closed the connection before sending the whole answer.")
            }
        }
        let start = buffer.startIndex
        let result = Data(buffer[start ..< start + count])
        buffer = Data(buffer[(start + count)...])
        return result
    }
}

/// Small POSIX helpers shared by the server and the client.
enum SocketIO {
    /// Close-on-exec (a helper the app spawns never inherits the socket) and
    /// no SIGPIPE (a vanished peer becomes an EPIPE error, not a crash).
    static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        #if canImport(Darwin)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #else
        _ = on // Linux has no SO_NOSIGPIPE; Posix.send passes MSG_NOSIGNAL instead.
        #endif
    }

    /// Accepted sockets inherit O_NONBLOCK from the listener on macOS; reads
    /// use poll() for their deadlines, so make them blocking again.
    static func setBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
    }

    static func setTimeout(_ fd: Int32, _ option: Int32, _ seconds: TimeInterval) {
        let clamped = max(0.001, seconds)
        var value = timeval()
        value.tv_sec = .init(clamped.rounded(.down))
        value.tv_usec = .init(((clamped - clamped.rounded(.down)) * 1_000_000).rounded())
        _ = setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Calls `body` with a `sockaddr_un` for `path`; nil when it does not fit.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0) else {
            return nil
        }
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// Loops send() until everything is written. False on EPIPE, ECONNRESET,
    /// a send timeout or any other error.
    static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let sent = Posix.send(fd, pointer, remaining)
                if sent > 0 {
                    pointer = pointer.advanced(by: sent)
                    remaining -= sent
                } else if sent < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func shutdownAndClose(_ fd: Int32) {
        _ = shutdown(fd, Int32(SHUT_RDWR))
        _ = Posix.close(fd)
    }
}

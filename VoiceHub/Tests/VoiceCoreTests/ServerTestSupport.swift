import Foundation
@testable import VoiceCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: Waiting for the list's owner

/// Tests: runs `body` on a background thread and returns its result. The
/// list's owner never runs a waited-for operation on the main queue
/// (`SpeechServerWriter.perform` traps there), so a test that needs an
/// operation's answer at once asks for it here. While it waits, the main
/// queue keeps running (an observer the operation reaches there still
/// answers). Off the main thread it just runs `body`.
func offMain<T>(_ body: () -> T) -> T {
    guard Thread.isMainThread else { return body() }
    return withoutActuallyEscaping(body) { body in
        // The background block holds the box, never the closure, and the box
        // lets go of it before `done` is signalled.
        let box = OffMainBox<T>(body)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            if let body = box.body { box.result = body() }
            box.body = nil
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        guard let result = box.result else { preconditionFailure("offMain gave no result") }
        return result
    }
}

/// `offMain` for a throwing `body`: its error is thrown here.
func offMain<T>(_ body: () throws -> T) throws -> T {
    try offMain { Result { try body() } }.get()
}

private final class OffMainBox<T>: @unchecked Sendable {
    var body: (() -> T)?
    var result: T?
    init(_ body: @escaping () -> T) { self.body = body }
}

extension SpeechServerPaths {
    /// Tests: Settings' Test (`check`) as the pane runs it, off the main
    /// thread: a round that answered is saved by the list's owner.
    @discardableResult
    func checkOffMain(_ server: SpeechServer) -> ServerRoundResult {
        offMain { check(server) }
    }
}

/// Tests: `SpeechServerConnect` as the pane's and the control commands'
/// queues call it, off the main thread (it waits for the list's owner).
struct OffMainConnect {
    let connect: SpeechServerConnect

    func pair(_ target: SpeechServerConnect.PairTarget, code: String, name: String = "", replacing: String? = nil,
              isCancelled: () -> Bool = { false }) -> ServerPairOutcome {
        offMain { connect.pair(target, code: code, name: name, replacing: replacing, isCancelled: isCancelled) }
    }

    func save(_ pending: PendingPairing, isCancelled: () -> Bool = { false }) -> ServerPairOutcome {
        offMain { connect.save(pending, isCancelled: isCancelled) }
    }

    func add(host: String, port: Int, key: String, name: String = "") -> ServerConnectOutcome {
        offMain { connect.add(host: host, port: port, key: key, name: name) }
    }

    func addAddress(host: String, to id: String) -> ServerConnectOutcome {
        offMain { connect.addAddress(host: host, to: id) }
    }
}

/// The per-server keys in memory, for tests (never the user's keychain).
final class MemoryServerKeyStore: ServerKeyStore {
    private let lock = NSLock()
    private var stored: [String: String]
    var failure: ServerKeyStoreError?
    /// Fails only `deleteKey` (a Keychain that refuses to delete).
    var deleteFailure: ServerKeyStoreError?
    /// Every call, in order ("load <item>", "save <item>", "delete <item>").
    private(set) var calls: [String] = []

    init(keys: [String: String] = [:]) { stored = keys }

    var keys: [String: String] { lock.lock(); defer { lock.unlock() }; return stored }

    private func note(_ call: String) { lock.lock(); calls.append(call); lock.unlock() }

    func loadKey(server: String) throws -> String? {
        note("load " + server)
        if let failure { throw failure }
        return keys[server]
    }

    func saveKey(_ key: String, server: String) throws {
        note("save " + server)
        if let failure { throw failure }
        guard let key = ServerKeyFormat.normalized(key) else { throw ServerKeyStoreError.invalidKey }
        lock.lock(); stored[server] = key; lock.unlock()
    }

    func deleteKey(server: String) throws {
        note("delete " + server)
        if let failure = failure ?? deleteFailure { throw failure }
        lock.lock()
        let refused = refusedDeletes.contains(server)
        if !refused { stored[server] = nil }
        lock.unlock()
        if refused { throw ServerKeyStoreError.keychain(status: -25293) }
    }

    func hasKey(server: String) -> Bool { failure == nil && keys[server] != nil }

    /// The items whose deletion the Keychain refuses (one item's approval
    /// denied), until `allowDelete`.
    private var refusedDeletes: Set<String> = []

    func refuseDelete(_ server: String) { lock.lock(); refusedDeletes.insert(server); lock.unlock() }
    func allowDelete(_ server: String) { lock.lock(); refusedDeletes.remove(server); lock.unlock() }
}

extension MemoryServerKeyStore {
    /// The key `server`'s own item holds (`SpeechServer.keyAccount`), as
    /// saved in `store` now; nil when the entry is gone or has no key.
    func savedKey(of server: String, in store: SpeechServerSettingsStore) -> String? {
        guard let entry = store.load().server(id: server) else { return nil }
        return keys[entry.keyAccount]
    }

    /// The items whose name starts with `server-<id>`'s id: an entry's item
    /// and any it no longer uses.
    func items(of server: String) -> [String: String] {
        keys.filter { $0.key == server || $0.key.hasPrefix(server + ".") }
    }
}

extension SpeechServersModel {
    /// Tests: runs the main queue until every save the pane handed to the
    /// list's owner has answered. False when one is still out after `timeout`.
    @discardableResult
    func waitForSaves(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isSaving, Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
        return !isSaving
    }
}

extension SpeechServerSettingsStore {
    /// Tests: a new entry and its key as Add saves them: one operation of
    /// the list's owner (write-new, then the switch to `settings`, which
    /// holds the new entry `id`). Throws when nothing was added.
    func addEntry(_ settings: SpeechServerSettings, id: String, key: String, keyStore: ServerKeyStore) throws {
        let owner = SpeechServerWriter.owner(of: self)
        let result = offMain { owner.perform(keys: keyStore) { tx in
            tx.writeKey(key, for: id, isCancelled: { false }) { saved, item -> ServerSettingsError? in
                guard saved.server(id: id) == nil, var entry = settings.server(id: id) else { return .invalidList }
                entry.keyItem = item
                var next = settings
                next.upsert(entry)
                saved = next
                return nil
            }
        } }
        switch result {
        case .switched: return
        case .refused(let error): throw error
        case .keychainFailed, .keyUnreadable: throw ServerKeyStoreError.keychain(status: -1)
        case .listNotSaved, .cancelled: throw ServerSettingsError.notSaved
        }
    }
}

/// Per-server keys in memory whose next `loadKey` stops, once, until released:
/// the pause between the legacy move's "is the entry's own item empty?" read
/// and its write, to race a save or a delete against it deterministically.
final class PausableKeyStore: ServerKeyStore {
    let inner = MemoryServerKeyStore()
    private let lock = NSLock()
    private var pauseNext = false
    /// Signalled when the paused `loadKey` has read and is waiting.
    let paused = DispatchSemaphore(value: 0)
    /// Signal it to let the paused `loadKey` return.
    let resume = DispatchSemaphore(value: 0)

    func pauseNextLoad() { lock.lock(); pauseNext = true; lock.unlock() }

    func loadKey(server: String) throws -> String? {
        let value = try inner.loadKey(server: server)
        lock.lock(); let pause = pauseNext; pauseNext = false; lock.unlock()
        if pause {
            paused.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        return value
    }

    func saveKey(_ key: String, server: String) throws { try inner.saveKey(key, server: server) }
    func deleteKey(server: String) throws { try inner.deleteKey(server: server) }
    func hasKey(server: String) -> Bool { inner.hasKey(server: server) }
}

/// The one server of tests written before the server list (issue #80).
enum TestServer {
    static let id = "test-server"
    static let server = SpeechServer(id: id, name: "Test server", host: "127.0.0.1")
    static let reference = server.reference
}

extension SpeechServerRouter {
    /// A router with one server in the list, whose client `makeClient` makes.
    convenience init(isSelected: @escaping () -> Bool,
                     makeClient: @escaping () throws -> SpeechServerService,
                     log: ServerFallbackLog?,
                     budget: ServerRoutingBudget = .standard,
                     now: @escaping () -> Date = Date.init,
                     diagnostics: @escaping (String) -> Void = { _ in },
                     stateChanged: @escaping () -> Void = {}) {
        self.init(isSelected: isSelected, servers: { [TestServer.server] }, makeClient: { _ in try makeClient() },
                  log: log, budget: budget, now: now, diagnostics: diagnostics, stateChanged: stateChanged)
    }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 standing in for a speech server in tests.
/// One request per connection (it always answers `Connection: close`); each
/// connection runs on its own thread, so a hanging answer blocks nothing else.
final class FakeSpeechServer {
    struct Request {
        let method: String
        let path: String
        let query: [String: String]
        /// Header names in lower case.
        let headers: [String: String]
        let body: Data
    }

    enum Answer {
        case reply(status: Int, contentType: String?, body: Data)
        /// Read the request, then never answer (until `stop`).
        case hang
        /// Read the request, then close the connection without an answer.
        case close
    }

    static func json(_ status: Int, _ object: Any) -> Answer {
        .reply(status: status, contentType: "application/json",
               body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    let port: Int
    private let listener: Int32
    private let handler: (Request) -> Answer
    private let lock = NSLock()
    private var recorded: [Request] = []
    private var stopped = false
    private let stopSignal = DispatchSemaphore(value: 0)
    private var hanging = 0

    var requests: [Request] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    init(handler: @escaping (Request) -> Answer) throws {
        self.handler = handler
        let (fd, port) = try Self.bindLoopback()
        guard listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        listener = fd
        self.port = port
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        let waiting = hanging
        lock.unlock()
        guard !wasStopped else { return }
        for _ in 0..<max(waiting, 0) { stopSignal.signal() }
        // The accept loop polls `stopped` and closes the listener itself.
    }

    /// A loopback port with nothing listening on it (bound, then closed).
    static func closedPort() throws -> Int {
        let (fd, port) = try bindLoopback()
        close(fd)
        return port
    }

    // MARK: Sockets

    private static func bindLoopback() throws -> (Int32, Int) {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        defer { close(listener) }
        while !isStopped {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 50) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            #if canImport(Darwin)
            // A client that gave up must not kill the test run with SIGPIPE.
            var yes: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
            Thread.detachNewThread { [self] in serve(connection) }
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        guard let request = readRequest(connection) else { return }
        lock.lock(); recorded.append(request); lock.unlock()
        switch handler(request) {
        case .close:
            return
        case .hang:
            lock.lock()
            let alreadyStopped = stopped
            if !alreadyStopped { hanging += 1 }
            lock.unlock()
            if !alreadyStopped { stopSignal.wait() }
        case .reply(let status, let contentType, let body):
            var head = "HTTP/1.1 \(status) Status\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            if let contentType { head += "Content-Type: \(contentType)\r\n" }
            head += "\r\n"
            writeAll(connection, Data(head.utf8) + body)
        }
    }

    private func readRequest(_ connection: Int32) -> Request? {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let chunk = readSome(connection) else { return nil }
            buffer.append(chunk)
            headerEnd = buffer.range(of: separator)
        }
        guard let end = headerEnd,
              let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["expect"]?.lowercased() == "100-continue" {
            writeAll(connection, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        var body = Data(buffer[end.upperBound...])
        let length = Int(headers["content-length"] ?? "") ?? 0
        while body.count < length {
            guard let chunk = readSome(connection) else { return nil }
            body.append(chunk)
        }
        let target = String(requestLine[1])
        let components = URLComponents(string: "http://fake\(target)")
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Request(method: String(requestLine[0]), path: components?.path ?? target,
                       query: query, headers: headers, body: body)
    }

    private func readSome(_ connection: Int32) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = recv(connection, &bytes, bytes.count, 0)
        guard count > 0 else { return nil }
        return Data(bytes[0..<count])
    }

    private func writeAll(_ connection: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                #if canImport(Glibc)
                let flags = Int32(MSG_NOSIGNAL)
                #else
                let flags: Int32 = 0
                #endif
                let sent = send(connection, raw.baseAddress! + offset, raw.count - offset, flags)
                guard sent > 0 else { return }
                offset += sent
            }
        }
    }
}

// Linux only (see Package.swift): the small part of Apple's Network.framework
// that Voice Hub's HTTP listener uses (`NWListener`, `NWConnection`,
// `NWEndpoint`), implemented on POSIX sockets and Dispatch, so
// `VoiceModelsServer.swift` is the same source on macOS and Linux. On macOS the
// real Network.framework is used and this target is not built.
//
// Semantics kept from Network.framework, as the listener relies on them:
// - a listener reports `.ready` once bound and listening, `.failed` when the
//   bind fails (for example EADDRINUSE), `.cancelled` after `cancel()`;
// - a connection is usable after `start(queue:)`; every callback runs on that
//   queue; `receive` delivers at most `maximumLength` bytes, `isComplete` at
//   end of stream; `send` reports `.contentProcessed` once the bytes are with
//   the kernel; `cancel()` closes it.
// - A wildcard listener is dual-stack (IPv6 with IPv4-mapped peers); peers are
//   reported as `.ipv4` for IPv4 (including IPv4-mapped IPv6) and `.ipv6`
//   otherwise.
import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

#if canImport(Glibc) || canImport(Musl)
private let streamSocketType = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
#else
private let streamSocketType = SOCK_STREAM
private let sendFlags: Int32 = 0
#endif

private func socketSend(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int, _ flags: Int32) -> Int {
    send(fd, bytes, count, flags)
}

/// Closes a socket after its last Dispatch source is cancelled.
private final class SourceCloser {
    private let fd: Int32
    private var remaining: Int
    private let lock = NSLock()

    init(fd: Int32, sources: Int) {
        self.fd = fd
        remaining = sources
    }

    func release() {
        lock.lock()
        remaining -= 1
        let last = remaining == 0
        lock.unlock()
        if last { close(fd) }
    }
}

public enum NWError: Error, Equatable, CustomDebugStringConvertible {
    case posix(POSIXErrorCode)

    static func current() -> NWError {
        .posix(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    public var debugDescription: String {
        switch self {
        case .posix(let code): return "POSIXErrorCode(rawValue: \(code.rawValue)): \(String(cString: strerror(code.rawValue)))"
        }
    }
}

public struct IPv4Address: Hashable, CustomDebugStringConvertible {
    public let rawValue: Data

    public init?(_ string: String) {
        var address = in_addr()
        guard string.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        rawValue = withUnsafeBytes(of: &address) { Data($0) }
    }

    init(bytes: Data) { rawValue = bytes }

    public var debugDescription: String {
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var copy = in_addr()
        _ = withUnsafeMutableBytes(of: &copy) { rawValue.copyBytes(to: $0) }
        guard inet_ntop(AF_INET, &copy, &buffer, socklen_t(buffer.count)) != nil else { return "?" }
        return String(cString: buffer)
    }
}

public struct IPv6Address: Hashable, CustomDebugStringConvertible {
    public let rawValue: Data

    public init?(_ string: String) {
        var address = in6_addr()
        guard string.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        rawValue = withUnsafeBytes(of: &address) { Data($0) }
    }

    init(bytes: Data) { rawValue = bytes }

    public var debugDescription: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var copy = in6_addr()
        _ = withUnsafeMutableBytes(of: &copy) { rawValue.copyBytes(to: $0) }
        guard inet_ntop(AF_INET6, &copy, &buffer, socklen_t(buffer.count)) != nil else { return "?" }
        return String(cString: buffer)
    }
}

public enum NWEndpoint: Hashable, CustomDebugStringConvertible {
    case hostPort(host: Host, port: Port)

    public enum Host: Hashable, CustomDebugStringConvertible {
        case name(String)
        case ipv4(IPv4Address)
        case ipv6(IPv6Address)

        public init(_ string: String) {
            if let v4 = IPv4Address(string) { self = .ipv4(v4) }
            else if let v6 = IPv6Address(string) { self = .ipv6(v6) }
            else { self = .name(string) }
        }

        public var debugDescription: String {
            switch self {
            case .name(let name): return name
            case .ipv4(let address): return address.debugDescription
            case .ipv6(let address): return address.debugDescription
            }
        }
    }

    public struct Port: RawRepresentable, Hashable, ExpressibleByIntegerLiteral, CustomDebugStringConvertible {
        public let rawValue: UInt16
        public init?(rawValue: UInt16) { self.rawValue = rawValue }
        public init(integerLiteral value: UInt16) { rawValue = value }
        public static let any: Port = 0
        public var debugDescription: String { String(rawValue) }
    }

    public var debugDescription: String {
        switch self {
        case .hostPort(let host, let port): return "\(host.debugDescription):\(port.rawValue)"
        }
    }
}

public final class NWParameters {
    public var allowLocalEndpointReuse = false
    public var requiredLocalEndpoint: NWEndpoint?

    public init() {}

    public static var tcp: NWParameters { NWParameters() }
}

// MARK: - Socket helpers

private func setNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    let fdFlags = fcntl(fd, F_GETFD, 0)
    _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
}

private func endpoint(from storage: sockaddr_storage) -> NWEndpoint? {
    var storage = storage
    switch Int32(storage.ss_family) {
    case AF_INET:
        return withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                var raw = address.pointee.sin_addr
                let bytes = withUnsafeBytes(of: &raw) { Data($0) }
                return .hostPort(host: .ipv4(IPv4Address(bytes: bytes)),
                                 port: .init(integerLiteral: UInt16(bigEndian: address.pointee.sin_port)))
            }
        }
    case AF_INET6:
        return withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                var raw = address.pointee.sin6_addr
                let bytes = withUnsafeBytes(of: &raw) { Data($0) }
                let port = NWEndpoint.Port(integerLiteral: UInt16(bigEndian: address.pointee.sin6_port))
                if bytes.prefix(12) == Data(repeating: 0, count: 10) + Data([0xff, 0xff]) {
                    return .hostPort(host: .ipv4(IPv4Address(bytes: bytes.suffix(4))), port: port)
                }
                return .hostPort(host: .ipv6(IPv6Address(bytes: bytes)), port: port)
            }
        }
    default:
        return nil
    }
}

// MARK: - Listener

public final class NWListener {
    public enum State: Equatable {
        case setup
        case waiting(NWError)
        case ready
        case failed(NWError)
        case cancelled
    }

    public var newConnectionHandler: ((NWConnection) -> Void)?
    public var stateUpdateHandler: ((State) -> Void)?

    public static let addressInUseWaitSeconds: TimeInterval = 2

    private let parameters: NWParameters
    private let requestedPort: NWEndpoint.Port
    private var queue: DispatchQueue?
    private var source: DispatchSourceRead?
    private var fd: Int32 = -1
    private var cancelled = false
    private let lock = NSLock()
    private var boundPort: NWEndpoint.Port?

    /// The port actually bound (useful when asking for port 0).
    public var port: NWEndpoint.Port? {
        lock.lock(); defer { lock.unlock() }
        return boundPort
    }

    /// Binds the host and port of `parameters.requiredLocalEndpoint`.
    public init(using parameters: NWParameters) throws {
        guard case .hostPort(_, let port)? = parameters.requiredLocalEndpoint else {
            throw NWError.posix(.EINVAL)
        }
        self.parameters = parameters
        self.requestedPort = port
    }

    /// Binds every local address (dual-stack) on `port`.
    public init(using parameters: NWParameters, on port: NWEndpoint.Port) throws {
        self.parameters = parameters
        self.requestedPort = port
    }

    public func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { [self] in
            guard !cancelled else { return }
            // A listener being replaced (a rebind after a key change) closes
            // its socket on its own queue a moment later; wait briefly for the
            // port rather than failing with EADDRINUSE.
            var opened = openSocket()
            let deadline = Date().addingTimeInterval(Self.addressInUseWaitSeconds)
            while case .failure(.posix(.EADDRINUSE)) = opened, Date() < deadline, !cancelled {
                usleep(20_000)
                opened = openSocket()
            }
            switch opened {
            case .failure(let error):
                stateUpdateHandler?(.failed(error))
            case .success(let fd):
                self.fd = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.acceptPending() }
                source.setCancelHandler { close(fd) }
                self.source = source
                source.resume()
                stateUpdateHandler?(.ready)
            }
        }
    }

    public func cancel() {
        let run = { [self] in
            guard !cancelled else { return }
            cancelled = true
            if let source { source.cancel() } else if fd >= 0 { close(fd) }
            source = nil
            fd = -1
            stateUpdateHandler?(.cancelled)
        }
        if let queue { queue.async(execute: run) } else { run() }
    }

    private func openSocket() -> Result<Int32, NWError> {
        let host: NWEndpoint.Host?
        if case .hostPort(let required, _)? = parameters.requiredLocalEndpoint { host = required } else { host = nil }
        let port = requestedPort.rawValue
        var family: Int32
        switch host {
        case .ipv4?: family = AF_INET
        case .ipv6?: family = AF_INET6
        case .name(let name)?:
            // Network.framework resolves names; the listener only ever passes
            // numeric hosts, so only "localhost" is mapped here.
            guard name.lowercased() == "localhost" else { return .failure(.posix(.EADDRNOTAVAIL)) }
            family = AF_INET
        case nil: family = AF_INET6
        }
        var fd = socket(family, streamSocketType, 0)
        if fd < 0, host == nil {
            family = AF_INET
            fd = socket(family, streamSocketType, 0)
        }
        guard fd >= 0 else { return .failure(.current()) }
        func fail() -> Result<Int32, NWError> {
            let error = NWError.current()
            close(fd)
            return .failure(error)
        }
        var one: Int32 = 1
        if parameters.allowLocalEndpointReuse {
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        if family == AF_INET6 {
            var v6only: Int32 = host == nil ? 0 : 1
            _ = setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
        }
        let bound: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            switch host {
            case .ipv4(let v4)?:
                _ = withUnsafeMutableBytes(of: &address.sin_addr) { v4.rawValue.copyBytes(to: $0) }
            case .name?:
                address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
            default:
                address.sin_addr.s_addr = 0
            }
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            var address = sockaddr_in6()
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            if case .ipv6(let v6)? = host {
                _ = withUnsafeMutableBytes(of: &address.sin6_addr) { v6.rawValue.copyBytes(to: $0) }
            }
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard bound == 0 else { return fail() }
        guard listen(fd, 128) == 0 else { return fail() }
        setNonBlocking(fd)
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        if named == 0, case .hostPort(_, let actual)? = endpoint(from: storage) {
            lock.lock(); boundPort = actual; lock.unlock()
        }
        return .success(fd)
    }

    private func acceptPending() {
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
            }
            guard client >= 0 else { return }  // EAGAIN, or an error the next event retries
            setNonBlocking(client)
            guard let peer = endpoint(from: storage), let handler = newConnectionHandler else {
                close(client)
                continue
            }
            handler(NWConnection(acceptedSocket: client, endpoint: peer))
        }
    }
}

// MARK: - Connection

public final class NWConnection {
    public enum State: Equatable {
        case setup
        case waiting(NWError)
        case preparing
        case ready
        case failed(NWError)
        case cancelled
    }

    public enum SendCompletion {
        case contentProcessed((NWError?) -> Void)
        case idempotent
    }

    public final class ContentContext {}

    public let endpoint: NWEndpoint
    public var stateUpdateHandler: ((State) -> Void)?

    /// How long a closing connection keeps reading (and discarding) what the
    /// peer still sends, so an early answer (401 before an upload finished)
    /// reaches the client instead of being lost to a TCP reset.
    static let lingerSeconds: Double = 2

    private let lock = NSLock()
    private var _state: State = .setup
    public var state: State {
        lock.lock(); defer { lock.unlock() }
        return _state
    }

    private var fd: Int32
    private var queue: DispatchQueue?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var readArmed = false
    private var writeArmed = false
    /// Once started, the sources' cancel handlers close the socket.
    private var sourcesOwnSocket = false
    private var pendingReceive: (maximum: Int, completion: (Data?, ContentContext?, Bool, NWError?) -> Void)?
    private var pendingSends: [(data: Data, offset: Int, completion: SendCompletion)] = []
    private var lingering = false

    init(acceptedSocket: Int32, endpoint: NWEndpoint) {
        self.fd = acceptedSocket
        self.endpoint = endpoint
    }

    deinit {
        if fd >= 0, !sourcesOwnSocket { close(fd) }
    }

    private func setState(_ state: State) {
        lock.lock(); _state = state; lock.unlock()
        stateUpdateHandler?(state)
    }

    public func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { [self] in
            guard state == .setup, fd >= 0 else { return }
            let fd = self.fd
            let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            read.setEventHandler { [weak self] in self?.readable() }
            write.setEventHandler { [weak self] in self?.writable() }
            // The descriptor is closed once both sources have let go of it.
            let closer = SourceCloser(fd: fd, sources: 2)
            read.setCancelHandler { closer.release() }
            write.setCancelHandler { closer.release() }
            sourcesOwnSocket = true
            readSource = read
            writeSource = write
            setState(.ready)
        }
    }

    public func receive(minimumIncompleteLength: Int, maximumLength: Int,
                        completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        guard let queue else { completion(nil, nil, true, .posix(.ENOTCONN)); return }
        queue.async { [self] in
            guard state == .ready, !lingering else {
                completion(nil, nil, true, .posix(.ECANCELED))
                return
            }
            pendingReceive = (max(1, maximumLength), completion)
            readable()
        }
    }

    public func send(content: Data?, completion: SendCompletion) {
        guard let queue else {
            if case .contentProcessed(let done) = completion { done(.posix(.ENOTCONN)) }
            return
        }
        queue.async { [self] in
            guard state == .ready, !lingering else {
                if case .contentProcessed(let done) = completion { done(.posix(.ECANCELED)) }
                return
            }
            pendingSends.append((content ?? Data(), 0, completion))
            writable()
        }
    }

    public func cancel() {
        guard let queue else {
            // Never started (a refused connection): close at once.
            lock.lock(); _state = .cancelled; lock.unlock()
            if fd >= 0 { close(fd); fd = -1 }
            return
        }
        queue.async { [self] in
            guard state != .cancelled else { return }
            let receive = pendingReceive
            pendingReceive = nil
            let sends = pendingSends
            pendingSends = []
            setState(.cancelled)
            receive?.completion(nil, nil, true, .posix(.ECANCELED))
            for send in sends {
                if case .contentProcessed(let done) = send.completion { done(.posix(.ECANCELED)) }
            }
            guard fd >= 0, readSource != nil else { return }
            // Half-close, then discard what the peer still sends for a moment,
            // so data we already wrote is not destroyed by a reset.
            _ = shutdown(fd, Int32(SHUT_WR))
            lingering = true
            armRead()
            // Keeps the connection alive until its sources are cancelled.
            queue.asyncAfter(deadline: .now() + Self.lingerSeconds) { self.closeSources() }
        }
    }

    // MARK: Internals (on `queue`)

    private func armRead() {
        guard let readSource, !readArmed else { return }
        readArmed = true
        readSource.resume()
    }

    private func disarmRead() {
        guard let readSource, readArmed else { return }
        readArmed = false
        readSource.suspend()
    }

    private func armWrite() {
        guard let writeSource, !writeArmed else { return }
        writeArmed = true
        writeSource.resume()
    }

    private func disarmWrite() {
        guard let writeSource, writeArmed else { return }
        writeArmed = false
        writeSource.suspend()
    }

    private func closeSources() {
        guard let read = readSource, let write = writeSource else { return }
        readSource = nil
        writeSource = nil
        fd = -1  // closed by the sources' cancel handlers
        // A suspended source must be resumed before its cancel handler can run.
        if !readArmed { read.resume() }
        if !writeArmed { write.resume() }
        readArmed = false
        writeArmed = false
        read.cancel()
        write.cancel()
    }

    private func readable() {
        guard fd >= 0 else { return }
        if lingering {
            var scratch = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = recv(fd, &scratch, scratch.count, 0)
                if count > 0 { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { armRead(); return }
                closeSources()  // end of stream or error: done lingering
                return
            }
        }
        guard let receive = pendingReceive else { disarmRead(); return }
        var buffer = [UInt8](repeating: 0, count: receive.maximum)
        let count = recv(fd, &buffer, buffer.count, 0)
        if count > 0 {
            pendingReceive = nil
            disarmRead()
            receive.completion(Data(buffer[0..<count]), ContentContext(), false, nil)
        } else if count == 0 {
            pendingReceive = nil
            disarmRead()
            receive.completion(nil, ContentContext(), true, nil)
        } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
            armRead()
        } else {
            let error = NWError.current()
            pendingReceive = nil
            disarmRead()
            receive.completion(nil, nil, false, error)
        }
    }

    private func writable() {
        guard fd >= 0 else { return }
        while var head = pendingSends.first {
            if head.offset < head.data.count {
                let written = head.data.withUnsafeBytes { buffer -> Int in
                    socketSend(fd, buffer.baseAddress! + head.offset, buffer.count - head.offset, sendFlags)
                }
                if written > 0 {
                    head.offset += written
                    pendingSends[0] = head
                    continue
                }
                if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    armWrite()
                    return
                }
                let error = NWError.current()
                pendingSends.removeFirst()
                disarmWrite()
                if case .contentProcessed(let done) = head.completion { done(error) }
                return
            }
            pendingSends.removeFirst()
            if case .contentProcessed(let done) = head.completion { done(nil) }
        }
        disarmWrite()
    }
}

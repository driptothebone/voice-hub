#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import VoiceHubControl

/// Real Unix sockets in a short temporary folder (socket paths must stay
/// under 104 bytes). Nothing here touches the installed app or the network.
final class ControlSocketTests: XCTestCase {
    private var root = ""
    private var servers: [ControlServer] = []

    override func setUpWithError() throws {
        let name = "vhc-" + UUID().uuidString.prefix(8).lowercased()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        let temporarySocket = temporary + "/control/voicehub.sock"
        // Audit/build roots can be longer than Darwin's Unix-socket limit.
        // Keep ordinary runs under TMPDIR, but fall back to a short test-only
        // directory when that full socket path cannot be represented.
        root = ControlEndpoint.fits(temporarySocket) ? temporary : "/tmp/" + name
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        XCTAssertTrue(ControlEndpoint.fits(socketPath), "temporary folder too deep for a socket path: \(socketPath)")
    }

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
        try? FileManager.default.removeItem(atPath: root)
    }

    private var socketPath: String { root + "/control/voicehub.sock" }

    private func startServer(path: String? = nil, limits: ControlServer.Limits = .init(),
                             calls: CallCounter? = nil,
                             handler: @escaping ControlServer.Handler = ControlSocketTests.echo) throws -> ControlServer {
        let server = ControlServer(socketPath: path ?? socketPath, limits: limits) { incoming, reply in
            calls?.add(incoming.request.cmd)
            handler(incoming, reply)
        }
        try server.start()
        servers.append(server)
        return server
    }

    /// Answers with one progress event, then echoes the command, arguments
    /// and body back.
    private static let echo: ControlServer.Handler = { incoming, reply in
        reply.event("progress", ["bytes": .int(incoming.body.count)])
        reply.succeed(["cmd": .string(incoming.request.cmd), "args": incoming.request.args,
                       "peer": .int(incoming.peerUID)], body: incoming.body)
    }

    private func send(_ cmd: String, args: JSONValue = [:], body: Data? = nil, path: String? = nil,
                      timeout: TimeInterval? = 10) throws -> (ControlReply, [ControlEvent]) {
        var events: [ControlEvent] = []
        let reply = try ControlClient(socketPath: path ?? socketPath)
            .send(ControlRequest(cmd: cmd, args: args), body: body, timeout: timeout) { events.append($0) }
        return (reply, events)
    }

    private func controlError(_ work: () throws -> Void, file: StaticString = #filePath,
                              line: UInt = #line) -> ControlError? {
        do {
            try work()
            XCTFail("expected a ControlError", file: file, line: line)
            return nil
        } catch let error as ControlError {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    private func serverError(_ work: () throws -> Void, file: StaticString = #filePath,
                             line: UInt = #line) -> ControlServerError? {
        do {
            try work()
            XCTFail("expected a ControlServerError", file: file, line: line)
            return nil
        } catch let error as ControlServerError {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    // MARK: - Permissions

    func testRequestBodiesShareOneBudget() {
        let slots = ConnectionSlots(maximum: 4, maximumBodyBytes: 100)
        XCTAssertTrue(slots.reserveBody(60))
        XCTAssertFalse(slots.reserveBody(41), "two uploads may not exceed the shared budget")
        XCTAssertTrue(slots.reserveBody(40))
        slots.releaseBody(60)
        XCTAssertTrue(slots.reserveBody(60))
        XCTAssertFalse(slots.reserveBody(1))
    }

    func testStartMakesAPrivateFolderAndSocketAndStopRemovesIt() throws {
        let server = try startServer()
        var info = stat()
        XCTAssertEqual(lstat(root + "/control", &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(socketPath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_uid, geteuid())
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    func testAnExistingControlFolderIsTightenedTo0700() throws {
        try FileManager.default.createDirectory(atPath: root + "/control", withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        _ = try startServer()
        var info = stat()
        XCTAssertEqual(lstat(root + "/control", &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    // MARK: - Round trip

    /// A result too big for one 1 MiB line (twenty 60,000-character history
    /// entries, then one entry over 1 MiB on its own) arrives whole, never
    /// truncated or refused.
    func testResultsLargerThanALineArriveWhole() throws {
        func history(_ texts: [String]) -> JSONValue {
            ["entries": .array(texts.enumerated().map { index, text in
                ["index": .int(index + 1), "id": .string(UUID().uuidString.lowercased()),
                 "date": "2026-10-04T08:00:00Z", "text": .string(text), "chars": .int(text.count)]
            })]
        }
        let twenty = history((0..<20).map { index in String(repeating: Character(UnicodeScalar(UInt8(65 + index))), count: 60_000) })
        let single = history([String(repeating: "é", count: 700_000)])   // 1.4 MB of UTF-8 in one entry
        for expected in [twenty, single] {
            _ = try startServer { _, reply in reply.succeed(expected) }
            let (reply, _) = try send("history.list")
            XCTAssertEqual(reply.result, expected)
            XCTAssertTrue(reply.body.isEmpty)
            servers.forEach { $0.stop() }
            servers = []
        }
    }

    func testRoundTripWithEventsAndMultiMegabyteBodiesBothWays() throws {
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        let size = 3 * 1024 * 1024 + 17
        var body = Data(count: size)
        body.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) }
        let (reply, events) = try send("echo", args: ["key": "value"], body: body)
        XCTAssertEqual(reply.result["cmd"], "echo")
        XCTAssertEqual(reply.result["args"], ["key": "value"])
        XCTAssertEqual(reply.result["peer"]?.intValue, Int(geteuid()))
        XCTAssertEqual(reply.body.count, size)
        XCTAssertTrue(reply.body == body, "the echoed body differs")
        XCTAssertEqual(events.map(\.event), ["progress"])
        XCTAssertEqual(events.first?.data["bytes"]?.intValue, size)
        XCTAssertEqual(calls.names, ["echo"])

        // A request without a body still works on the same server.
        let (empty, _) = try send("app.info")
        XCTAssertEqual(empty.result["cmd"], "app.info")
        XCTAssertTrue(empty.body.isEmpty)
    }

    func testRepliesFromTheMainThreadKeepTheirOrder() throws {
        // App handlers answer from main (call.onMain); those writes are queued
        // so the UI never blocks, and must still arrive in order and whole.
        let size = 2 * 1024 * 1024 + 5
        var body = Data(count: size)
        body.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) }
        let expectedBody = body
        _ = try startServer { _, reply in
            DispatchQueue.main.async {
                XCTAssertTrue(Thread.isMainThread)
                for step in 0 ..< 50 { reply.event("progress", ["step": .int(step)]) }
                reply.succeed(["done": true], body: expectedBody)
            }
        }
        let path = socketPath
        let outcome = Box<(ControlReply, [Int])?>(nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var steps: [Int] = []
            let reply = try? ControlClient(socketPath: path)
                .send(ControlRequest(cmd: "main"), body: nil, timeout: 10) { steps.append($0.data["step"]?.intValue ?? -1) }
            outcome.value = reply.map { ($0, steps) }
            done.signal()
        }
        // The test runs on main: keep it turning so the handler can run.
        let deadline = Date().addingTimeInterval(10)
        while done.wait(timeout: .now()) != .success, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard let (reply, steps) = outcome.value else { return XCTFail("no reply") }
        XCTAssertEqual(steps, Array(0 ..< 50))
        XCTAssertEqual(reply.result["done"], true)
        XCTAssertTrue(reply.body == expectedBody, "the body differs")
    }

    func testAppErrorsReachTheClientWithHintAndDetails() throws {
        _ = try startServer { _, reply in
            reply.fail(.notFound, "No such setting.", hint: "voice-hub settings list", details: ["available": ["a"]])
        }
        let error = controlError { _ = try send("settings.get") }
        XCTAssertEqual(error, ControlError(.notFound, "No such setting.", hint: "voice-hub settings list",
                                           details: ["available": ["a"]]))
    }

    // MARK: - Refusals before the handler

    func testHTTPRequestGetsAPlainForbiddenAndNeverReachesTheHandler() throws {
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        let browser = "GET /status HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.com\r\n\r\n"
        XCTAssertEqual(try rawExchange(Data(browser.utf8)), ControlServer.httpForbidden)
        let post = "POST /api HTTP/1.0\r\nContent-Length: 2\r\n\r\n{}"
        XCTAssertEqual(String(decoding: try rawExchange(Data(post.utf8)), as: UTF8.self),
                       "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(calls.names, [])
    }

    func testRequestWithATopLevelOriginIsForbidden() throws {
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        let line = #"{"v":1,"id":"o1","cmd":"app.info","origin":"https://example.com","body_bytes":0}"# + "\n"
        let result = try resultLine(try rawExchange(Data(line.utf8)))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.id, "o1")
        XCTAssertEqual(result.error?.code, .forbidden)
        XCTAssertEqual(calls.names, [])
    }

    func testBadJSONAndBadFramesAreBadRequests() throws {
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        for line in ["not json", "[1,2]", #"{"v":2,"id":"x","cmd":"app.info"}"#, #"{"v":1,"cmd":""}"#,
                     #"{"v":1,"cmd":"app.info","body_bytes":-1}"#, #"{"cmd":"app.info"}"#] {
            let result = try resultLine(try rawExchange(Data((line + "\n").utf8)))
            XCTAssertEqual(result.error?.code, .badRequest, line)
        }
        // More bytes than body_bytes announced.
        let extra = try resultLine(try rawExchange(Data((#"{"v":1,"id":"e","cmd":"x","body_bytes":1}"# + "\nabc").utf8)))
        XCTAssertEqual(extra.error?.code, .badRequest)
        XCTAssertEqual(extra.id, "e")
        XCTAssertEqual(calls.names, [])
    }

    func testDeeplyNestedRequestsAreBadRequestsAndTheServerKeepsServing() throws {
        // A few hundred levels used to overflow a connection thread's stack in
        // the recursive decoder and kill the whole app.
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        let prefix = #"{"v":1,"id":"deep","cmd":"x","args":"#
        let balanced = prefix + String(repeating: "[", count: 480) + String(repeating: "]", count: 480) + "}\n"
        let fill = ControlProtocol.maximumLineBytes - prefix.utf8.count
        let unclosed = prefix + String(repeating: "[", count: fill) + "\n"
        let bare = String(repeating: "[", count: ControlProtocol.maximumLineBytes) + "\n"
        for (name, line) in [("balanced", balanced), ("1 MiB unclosed", unclosed), ("1 MiB bare", bare)] {
            XCTAssertLessThanOrEqual(line.utf8.count - 1, ControlProtocol.maximumLineBytes, name)
            let result = try resultLine(try rawExchange(Data(line.utf8)))
            XCTAssertFalse(result.ok, name)
            XCTAssertEqual(result.error?.code, .badRequest, name)
            XCTAssertEqual(result.error?.message, "The request nests more than 64 levels deep.", name)
            XCTAssertEqual(try send("after").0.result["cmd"], "after", "the server must keep serving after \(name)")
        }
        XCTAssertEqual(calls.names, ["after", "after", "after"])
    }

    func testTheDeepestAllowedRequestIsServed() throws {
        // The limit is not off by one, and parsing a request at the limit on
        // a connection thread (512 KiB stack, debug build) is safe.
        _ = try startServer { incoming, reply in
            var depth = 0
            var value = incoming.request.args
            while let inner = value.arrayValue?.first { depth += 1; value = inner }
            reply.succeed(["depth": .int(depth)])
        }
        let allowed = JSONValue.maximumNestingDepth - 1  // one level is the request object
        var args: JSONValue = 1
        for _ in 0 ..< allowed { args = .array([args]) }
        XCTAssertEqual(try send("deep", args: args).0.result["depth"], .int(allowed))
        args = .array([args])
        XCTAssertEqual(controlError { _ = try send("deeper", args: args) }?.code, .badRequest)
    }

    func testParseRequestRules() {
        func code(_ text: String) -> ControlErrorCode? {
            if case .failure(let error) = ControlServer.parseRequest(Data(text.utf8)) { return error.code }
            return nil
        }
        XCTAssertNil(code(#"{"v":1,"id":"a","cmd":"status","args":{},"body_bytes":0}"#))
        XCTAssertNil(code(#"{"v":1,"cmd":"status"}"# + "\r"), "a CRLF line is fine")
        XCTAssertEqual(code(#"{"v":1,"cmd":"status","origin":null}"#), .forbidden)
        XCTAssertEqual(code(#"{"v":1,"cmd":"status","body_bytes":536870913}"#), .badRequest)
        XCTAssertNil(code(#"{"v":1,"cmd":"status","body_bytes":536870912}"#))
        XCTAssertEqual(code(#"{"v":"1","cmd":"status"}"#), .badRequest)
        XCTAssertEqual(code(#"{"v":1,"cmd":5}"#), .badRequest)
        XCTAssertEqual(code(#""text""#), .badRequest)

        // Nesting is refused by the byte scan before any decoder runs.
        let deep = #"{"v":1,"cmd":"status","args":"# + String(repeating: "[", count: 64) + String(repeating: "]", count: 64) + "}"
        guard case .failure(let tooDeep) = ControlServer.parseRequest(Data(deep.utf8)) else { return XCTFail("deep") }
        XCTAssertEqual(tooDeep.code, .badRequest)
        XCTAssertEqual(tooDeep.message, "The request nests more than 64 levels deep.")
        let fits = #"{"v":1,"cmd":"status","args":"# + String(repeating: "[", count: 63) + String(repeating: "]", count: 63) + "}"
        XCTAssertNil(code(fits))
        guard case .failure(let nul) = ControlServer.parseRequest(Data([0x7B, 0x00, 0x7D])) else { return XCTFail("NUL") }
        XCTAssertEqual(nul.message, "The request is not UTF-8 JSON.")
        let utf16 = #"{"v":1,"cmd":"status"}"#.data(using: .utf16LittleEndian)!
        guard case .failure(let wide) = ControlServer.parseRequest(utf16) else { return XCTFail("UTF-16") }
        XCTAssertEqual(wide.message, "The request is not UTF-8 JSON.")
    }

    func testLooksLikeHTTP() {
        for line in ["GET / HTTP/1.1", "POST /stt HTTP/1.0\r", "OPTIONS * HTTP/1.1", "GET /x?y=1 HTTP/1.1 extra"] {
            XCTAssertTrue(ControlServer.looksLikeHTTP(Data(line.utf8)), line)
        }
        for line in ["get / HTTP/1.1", "GET  / HTTP/1.1", "GET / HTTP/2", "GET / HTTP/1.", "GET /",
                     #"{"v":1,"cmd":"GET / HTTP/1.1"}"#, ""] {
            XCTAssertFalse(ControlServer.looksLikeHTTP(Data(line.utf8)), line)
        }
    }

    func testOversizeRequestLineIsABadRequest() throws {
        let calls = CallCounter()
        _ = try startServer(calls: calls)
        let line = Data(repeating: UInt8(ascii: "a"), count: ControlProtocol.maximumLineBytes + 16)
        let result = try resultLine(try rawExchange(line))
        XCTAssertEqual(result.error?.code, .badRequest)
        XCTAssertEqual(calls.names, [])
    }

    func testIdleClientAndStalledBodyAreClosedAfterTheirTimeouts() throws {
        var limits = ControlServer.Limits()
        limits.headerTimeout = 0.3
        limits.bodyProgressTimeout = 0.3
        let calls = CallCounter()
        _ = try startServer(limits: limits, calls: calls)

        let started = Date()
        let idle = try rawExchange(Data(), readTimeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "the idle client was not closed")
        XCTAssertEqual(try resultLine(idle).error?.code, .timeout)

        let stalled = try rawExchange(Data((#"{"v":1,"id":"s","cmd":"x","body_bytes":10}"# + "\nabc").utf8),
                                      readTimeout: 5)
        let result = try resultLine(stalled)
        XCTAssertEqual(result.error?.code, .timeout)
        XCTAssertEqual(result.id, "s")
        XCTAssertEqual(calls.names, [])
    }

    func testPeerUIDPolicy() throws {
        XCTAssertTrue(ControlServer.peerAllowed(peerUID: 501, serverUID: 501))
        XCTAssertFalse(ControlServer.peerAllowed(peerUID: 502, serverUID: 501))
        XCTAssertFalse(ControlServer.peerAllowed(peerUID: 0, serverUID: 501), "not even root")

        // Tests cannot switch users, so make the server expect someone else.
        var limits = ControlServer.Limits()
        limits.allowedPeerUID = geteuid() &+ 1
        let calls = CallCounter()
        _ = try startServer(limits: limits, calls: calls)
        let error = controlError { _ = try send("app.info") }
        XCTAssertEqual(error?.code, .forbidden)
        XCTAssertTrue(error?.message.contains("another user") == true, error?.message ?? "")
        XCTAssertEqual(calls.names, [])
    }

    // MARK: - Socket file lifecycle

    func testStaleSocketFileIsReplaced() throws {
        try makePrivateControlFolder()
        makeStaleSocket(at: socketPath)
        var info = stat()
        XCTAssertEqual(lstat(socketPath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
        let staleFile = Self.fileIdentity(info)

        _ = try startServer()
        XCTAssertEqual(lstat(socketPath, &info), 0)
        XCTAssertNotEqual(Self.fileIdentity(info), staleFile)
        XCTAssertEqual(try send("status").0.result["cmd"], "status")
    }

    func testALiveServersSocketIsNeverTaken() throws {
        let first = try startServer()
        let second = ControlServer(socketPath: socketPath) { _, reply in reply.succeed(["second": true]) }
        XCTAssertEqual(serverError { try second.start() }, .alreadyRunning)
        second.stop()
        XCTAssertEqual(try send("status").0.result["cmd"], "status", "the first server must keep serving")

        // stop() removes only the socket file this server created.
        unlink(socketPath)
        makeStaleSocket(at: socketPath)
        first.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
    }

    func testServersRacingForAStaleSocketNeverBothWin() throws {
        // Two instances that start together after a crash: exactly one may own
        // the socket; the other must hear alreadyRunning and must not delete
        // the winner's socket file on its way out.
        try makePrivateControlFolder()
        let path = socketPath
        for round in 0 ..< 25 {
            makeStaleSocket(at: path)
            let racers = (0 ..< 3).map { _ in ControlServer(socketPath: path, handler: Self.echo) }
            let gate = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let outcomes = CallCounter()
            for racer in racers {
                group.enter()
                Thread {
                    gate.wait()
                    do {
                        try racer.start()
                        outcomes.add("ok")
                    } catch let error as ControlServerError {
                        outcomes.add(error == .alreadyRunning ? "alreadyRunning" : "\(error)")
                    } catch {
                        outcomes.add("other: \(error)")
                    }
                    group.leave()
                }.start()
            }
            usleep(20_000)
            racers.forEach { _ in gate.signal() }
            XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
            XCTAssertEqual(outcomes.names.sorted(), ["alreadyRunning", "alreadyRunning", "ok"], "round \(round)")
            XCTAssertEqual(try send("status").0.result["cmd"], "status", "round \(round): the winner must answer")
            racers.forEach { $0.stop() }
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "round \(round): the winner removes its socket")
            unlink(path)
        }
    }

    func testOnlyTheOwnerLockHolderMayReplaceAStaleSocket() throws {
        // Another instance holds the owner lock (it is mid-start, or running):
        // this one must not unlink or bind, even though the socket looks stale.
        try makePrivateControlFolder()
        makeStaleSocket(at: socketPath)
        var info = stat()
        XCTAssertEqual(lstat(socketPath, &info), 0)
        let staleFile = Self.fileIdentity(info)
        let lockPath = ControlServer.lockPath(forSocket: socketPath)
        XCTAssertEqual(lockPath, root + "/control/voicehub.sock.lock")
        let other = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(other, 0)
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0)

        let server = ControlServer(socketPath: socketPath, handler: Self.echo)
        servers.append(server)
        XCTAssertEqual(serverError { try server.start() }, .alreadyRunning)
        XCTAssertEqual(lstat(socketPath, &info), 0, "the stale socket must be left alone")
        XCTAssertEqual(Self.fileIdentity(info), staleFile)

        // Once the other instance lets go, the stale socket is replaced.
        close(other)
        try server.start()
        XCTAssertEqual(lstat(socketPath, &info), 0)
        XCTAssertNotEqual(Self.fileIdentity(info), staleFile)
        XCTAssertEqual(try send("status").0.result["cmd"], "status")
    }

    func testTheOwnerLockIsHeldWhileRunningAndReleasedByStop() throws {
        let first = try startServer()
        let lockPath = ControlServer.lockPath(forSocket: socketPath)
        var info = stat()
        XCTAssertEqual(lstat(lockPath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(info.st_mode & 0o077, 0, "the lock file is private")
        XCTAssertEqual(info.st_uid, geteuid())

        let probe = open(lockPath, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(probe, 0)
        defer { close(probe) }
        XCTAssertNotEqual(flock(probe, LOCK_EX | LOCK_NB), 0, "a running server holds the lock")
        XCTAssertEqual(errno, EWOULDBLOCK)

        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath), "the lock file is kept, never deleted")
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), 0, "stop() releases the lock")
        XCTAssertEqual(flock(probe, LOCK_UN), 0)

        // A start that fails after taking the lock releases it again.
        FileManager.default.createFile(atPath: socketPath, contents: Data("not a socket".utf8))
        guard case .unsafePath = serverError({ try first.start() }) else { return XCTFail("file at the socket path") }
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), 0, "a failed start must not keep the lock")
        XCTAssertEqual(flock(probe, LOCK_UN), 0)

        // And a later start works.
        unlink(socketPath)
        try first.start()
        XCTAssertEqual(try send("status").0.result["cmd"], "status")
    }

    func testASymlinkedLockFileIsRefused() throws {
        try makePrivateControlFolder()
        let target = root + "/elsewhere"
        FileManager.default.createFile(atPath: target, contents: Data("keep".utf8))
        try FileManager.default.createSymbolicLink(atPath: ControlServer.lockPath(forSocket: socketPath),
                                                   withDestinationPath: target)
        guard case .unsafePath = serverError({ _ = try startServer() }) else { return XCTFail("symlinked lock file") }
        XCTAssertEqual(FileManager.default.contents(atPath: target), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    func testUnsafeLocationsAreRefused() throws {
        let manager = FileManager.default
        // The socket folder is a symlink.
        try manager.createDirectory(atPath: root + "/real", withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        try manager.createSymbolicLink(atPath: root + "/control", withDestinationPath: root + "/real")
        guard case .unsafePath = serverError({ _ = try startServer() }) else { return XCTFail("symlinked folder") }
        XCTAssertFalse(manager.fileExists(atPath: root + "/real/voicehub.sock"))

        // The socket folder is a file.
        manager.createFile(atPath: root + "/file", contents: Data())
        guard case .unsafePath = serverError({ _ = try startServer(path: root + "/file/voicehub.sock") }) else {
            return XCTFail("file as folder")
        }

        // A folder owned by another user (root).
        guard case .unsafePath = serverError({ _ = try startServer(path: "/usr/voicehub-test.sock") }) else {
            return XCTFail("foreign folder")
        }

        // Something that is not a socket sits at the socket path.
        try manager.createDirectory(atPath: root + "/c2/control", withIntermediateDirectories: true)
        manager.createFile(atPath: root + "/c2/control/voicehub.sock", contents: Data("keep".utf8))
        guard case .unsafePath = serverError({ _ = try startServer(path: root + "/c2/control/voicehub.sock") }) else {
            return XCTFail("regular file at the socket path")
        }
        XCTAssertEqual(manager.contents(atPath: root + "/c2/control/voicehub.sock"), Data("keep".utf8))

        // A symlink at the socket path.
        try manager.createDirectory(atPath: root + "/c3/control", withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: root + "/c3/control/voicehub.sock", withDestinationPath: root + "/file")
        guard case .unsafePath = serverError({ _ = try startServer(path: root + "/c3/control/voicehub.sock") }) else {
            return XCTFail("symlink at the socket path")
        }

        // An override folder that others may write to.
        try manager.createDirectory(atPath: root + "/shared", withIntermediateDirectories: false)
        chmod(root + "/shared", 0o777)
        guard case .unsafePath = serverError({ _ = try startServer(path: root + "/shared/vh.sock") }) else {
            return XCTFail("group/world-writable folder")
        }
    }

    func testPathTooLongIsRefused() {
        let path = root + "/" + String(repeating: "x", count: 120) + ".sock"
        XCTAssertFalse(ControlEndpoint.fits(path))
        XCTAssertEqual(serverError { _ = try startServer(path: path) }, .pathTooLong)
        XCTAssertEqual(controlError { _ = try send("status", path: path) }?.code, .notRunning)
    }

    // MARK: - Client failures

    func testClientReportsNotRunning() throws {
        XCTAssertEqual(controlError { _ = try send("status") }?.code, .notRunning)
        try makePrivateControlFolder()
        makeStaleSocket(at: socketPath)
        // A refused connect is retried briefly (a full backlog refuses too),
        // but a socket nobody listens on still reads as not running quickly.
        let started = Date()
        let error = controlError { _ = try send("status") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(error?.code, .notRunning)
        XCTAssertEqual(error?.hint, "Start it with: voice-hub app launch")
    }

    func testABurstOfClientsIsNeverToldNotRunning() throws {
        // Many agents at once: those over the connection cap hear "busy"
        // (try again); none may hear "not running" from a live app.
        _ = try startServer { incoming, reply in
            usleep(20_000)
            Self.echo(incoming, reply)
        }
        let clients = 64
        let path = socketPath
        let gate = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let outcomes = CallCounter()
        for _ in 0 ..< clients {
            group.enter()
            Thread {
                gate.wait()
                do {
                    _ = try ControlClient(socketPath: path)
                        .send(ControlRequest(cmd: "status"), body: nil, timeout: 10) { _ in }
                    outcomes.add("ok")
                } catch let error as ControlError {
                    outcomes.add(error.code.rawValue)
                } catch {
                    outcomes.add("other: \(error)")
                }
                group.leave()
            }.start()
        }
        usleep(200_000)
        for _ in 0 ..< clients { gate.signal() }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        let names = outcomes.names
        XCTAssertEqual(names.count, clients)
        XCTAssertEqual(Set(names).subtracting(["ok", "busy"]), [], "\(names)")
        XCTAssertGreaterThan(names.filter { $0 == "ok" }.count, 0)
    }

    func testClientSeesAProtocolErrorWhenTheServerClosesEarly() throws {
        // A handler that drops its replier without answering: the connection
        // closes instead of hanging.
        let server = try startServer { _, reply in reply.event("progress", ["step": 1]) }
        var events: [ControlEvent] = []
        do {
            _ = try ControlClient(socketPath: socketPath)
                .send(ControlRequest(cmd: "status"), body: nil, timeout: 5) { events.append($0) }
            XCTFail("expected a protocol error")
        } catch let error as ControlError {
            XCTAssertEqual(error.code, .protocolError)
            XCTAssertEqual(error.message, "Voice Hub closed the connection before answering.")
        }
        XCTAssertEqual(events.map(\.event), ["progress"])
        XCTAssertTrue(waitUntil { server.activeConnections == 0 }, "the dropped connection kept its slot")
    }

    func testClientTimesOutWhenTheAppNeverAnswers() throws {
        let held = HeldRepliers()
        _ = try startServer { _, reply in held.add(reply) }
        let started = Date()
        XCTAssertEqual(controlError { _ = try send("status", timeout: 0.3) }?.code, .timeout)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        held.failAll()
    }

    func testClientThatHangsUpMidReplyDoesNotCrashTheServer() throws {
        let clientGone = DispatchSemaphore(value: 0)
        let handlerDone = DispatchSemaphore(value: 0)
        let noticed = Flag()
        let server = try startServer { incoming, reply in
            guard incoming.request.cmd == "big" else { return Self.echo(incoming, reply) }
            clientGone.wait()
            let blob: JSONValue = ["blob": .string(String(repeating: "x", count: 256 * 1024))]
            for _ in 0 ..< 64 where reply.isConnected { reply.event("progress", blob) }
            noticed.set(!reply.isConnected)
            reply.succeed(["done": true], body: Data(count: 4 * 1024 * 1024))
            handlerDone.signal()
        }
        let fd = try rawConnect()
        XCTAssertTrue(SocketIO.sendAll(fd, Data((#"{"v":1,"id":"b","cmd":"big"}"# + "\n").utf8)))
        close(fd)
        clientGone.signal()
        XCTAssertEqual(handlerDone.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(noticed.value, "writes to a vanished client must report failure")
        XCTAssertTrue(waitUntil { server.activeConnections == 0 })
        XCTAssertEqual(try send("after").0.result["cmd"], "after", "the server must keep serving")
    }

    func testConnectionsOverTheCapAreToldBusy() throws {
        var limits = ControlServer.Limits()
        limits.maximumConnections = 1
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        _ = try startServer(limits: limits) { incoming, reply in
            entered.signal()
            release.wait()
            Self.echo(incoming, reply)
        }
        let firstDone = DispatchSemaphore(value: 0)
        let firstResult = Box<String?>(nil)
        DispatchQueue.global().async {
            firstResult.value = try? self.send("first").0.result["cmd"]?.stringValue
            firstDone.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(controlError { _ = try send("second") }?.code, .busy)
        release.signal()
        XCTAssertEqual(firstDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(firstResult.value, "first")
    }

    // MARK: - Local only

    func testNoTCPListenerIsCreated() throws {
        let lsof = "/usr/sbin/lsof"
        guard FileManager.default.isExecutableFile(atPath: lsof) else { throw XCTSkip("lsof is not available") }
        let pid = String(getpid())
        let before = try run(lsof, ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN"])
        _ = try startServer()
        XCTAssertEqual(try send("status").0.result["cmd"], "status")
        let after = try run(lsof, ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN"])
        XCTAssertEqual(after, before, "starting the control server opened a TCP listener")
        let unix = try run(lsof, ["-nP", "-a", "-p", pid, "-U"])
        XCTAssertTrue(unix.contains("voicehub.sock"), "the control server should be a Unix socket:\n\(unix)")
    }

    // MARK: - Helpers

    private func makePrivateControlFolder() throws {
        try FileManager.default.createDirectory(atPath: root + "/control", withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// A socket file nobody listens on, as a crashed app leaves behind.
    private func makeStaleSocket(at path: String) {
        let fd = socket(AF_UNIX, Posix.streamType, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(SocketIO.withAddress(path) { posixBind(fd, $0, $1) }, 0)
        close(fd)
        // Back-date it: Linux file systems reuse a freed inode number at once,
        // so a replacement is told apart by inode *and* modification time.
        var times = [timeval(), timeval()]
        times[0].tv_sec = 1_000_000
        times[1].tv_sec = 1_000_000
        XCTAssertEqual(utimes(path, &times), 0)
    }

    /// Inode plus modification second: identifies one socket file.
    private static func fileIdentity(_ info: stat) -> String {
        #if canImport(Darwin)
        return "\(info.st_ino)/\(info.st_mtimespec.tv_sec)"
        #else
        return "\(info.st_ino)/\(info.st_mtim.tv_sec)"
        #endif
    }

    private func rawConnect(path: String? = nil, readTimeout: TimeInterval = 5) throws -> Int32 {
        let fd = socket(AF_UNIX, Posix.streamType, 0)
        guard fd >= 0 else { throw ControlError(.failed, "socket failed") }
        SocketIO.prepare(fd)
        SocketIO.setTimeout(fd, SO_RCVTIMEO, readTimeout)
        guard SocketIO.withAddress(path ?? socketPath, { connect(fd, $0, $1) }) == 0 else {
            close(fd)
            throw ControlError(.notRunning, "connect failed: errno \(errno)")
        }
        return fd
    }

    /// Sends raw bytes and reads everything until the server closes.
    private func rawExchange(_ data: Data, readTimeout: TimeInterval = 5) throws -> Data {
        let fd = try rawConnect(readTimeout: readTimeout)
        defer { close(fd) }
        if !data.isEmpty { _ = SocketIO.sendAll(fd, data) }
        var received = Data()
        let size = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: size)
        while true {
            let count = recv(fd, &chunk, size, 0)
            if count <= 0 { break }
            received.append(contentsOf: chunk[0 ..< count])
        }
        return received
    }

    private func resultLine(_ data: Data) throws -> ControlResult {
        guard let newline = data.firstIndex(of: 10) else {
            throw ControlError(.protocolError, "no result line in \(String(decoding: data, as: UTF8.self))")
        }
        guard case .result(let result) = try ControlWire.decodeServerLine(Data(data[..<newline])) else {
            throw ControlError(.protocolError, "not a result line")
        }
        return result
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }
}

// MARK: - Thread-safe test helpers

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func add(_ name: String) { lock.lock(); recorded.append(name); lock.unlock() }
    var names: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
}

private final class HeldRepliers: @unchecked Sendable {
    private let lock = NSLock()
    private var repliers: [ControlReplier] = []
    func add(_ reply: ControlReplier) { lock.lock(); repliers.append(reply); lock.unlock() }
    func failAll() {
        lock.lock(); let all = repliers; repliers = []; lock.unlock()
        all.forEach { $0.fail(.failed, "test finished") }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return stored }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

#if canImport(Darwin)
private let posixBind = Darwin.bind
#else
private let posixBind = Glibc.bind
#endif

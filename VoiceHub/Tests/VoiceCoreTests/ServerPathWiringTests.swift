import XCTest
@testable import VoiceCore

/// The client pieces the path rules need (issue #80 PR 3) and the Mac-only
/// wiring around them (`NWPathMonitor`, wake, the tick, launch), which the
/// Linux build cannot run: their decisions are Foundation-only functions
/// tested here, and the wiring is checked in the source.
final class ServerPathWiringTests: XCTestCase {
    private let key = "vhk_test0001_fakeSecretForTestsOnly0123456789"
    private var servers: [FakeSpeechServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
        super.tearDown()
    }

    private func endpoint(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer) throws -> ServerEndpoint {
        let server = try FakeSpeechServer(handler: handler)
        servers.append(server)
        return try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: server.port))
    }

    private func error(_ work: () throws -> Void) -> Error? {
        do { try work(); return nil } catch { return error }
    }

    // MARK: Client

    func testNetworkClosedIsReadFromTheServersAnswer() {
        func reply(_ body: String) -> SpeechServerClient.Reply {
            SpeechServerClient.Reply(status: 403, contentType: "application/json", body: Data(body.utf8))
        }
        XCTAssertEqual(SpeechServerClient.statusError(reply(
            #"{"error":"network_closed","network":"lan","hint":"On the server run: voice-hub --yes network lan on"}"#)),
                       .networkClosed(network: "lan"))
        XCTAssertEqual(SpeechServerClient.statusError(reply(#"{"error":"network_closed","network":"tailscale"}"#)),
                       .networkClosed(network: "tailscale"))
        XCTAssertEqual(SpeechServerClient.statusError(reply(#"{"error":"network_closed","network":"elsewhere"}"#)),
                       .forbidden(reason: nil), "only the documented networks")
        XCTAssertEqual(SpeechServerError.networkClosed(network: "lan").reason, "network_closed")
        XCTAssertEqual(ServerLight.from(.networkClosed(network: "tailscale")), .offline(.networkClosed(network: "tailscale")))
        XCTAssertEqual(ServerLight.offline(.networkClosed(network: "tailscale")).detailKey,
                       "Tailscale sharing is off on this server. On the server run: voice-hub --yes network tailscale on")
    }

    func testHealthGivesTheCandidateAndAHealthOnlyClientSendsNoKey() throws {
        var seen: [String: String] = [:]
        let lock = NSLock()
        let address = try endpoint { request in
            lock.lock(); seen = request.headers; lock.unlock()
            return FakeSpeechServer.json(200, ["status": "ok", "whisper": true, "id": "6F1C2A4E-0000-4000-8000-00000000000A",
                                               "platform": "linux"])
        }
        let health = try SpeechServerClient(healthOnly: address).health()
        XCTAssertEqual(health.id, "6f1c2a4e-0000-4000-8000-00000000000a", "canonical")
        XCTAssertEqual(health.platform, "linux")
        XCTAssertEqual(health.candidate, .candidate("6f1c2a4e-0000-4000-8000-00000000000a"))
        lock.lock(); let headers = seen; lock.unlock()
        XCTAssertNil(headers["authorization"], "/health before the binding steps carries no key")
        XCTAssertEqual(ServerHealth(status: "ok", version: nil, whisper: true, kokoro: false, piper: false).candidate, .olderServer)
    }

    func testServerInfoOfAnOlderServerIsA404() throws {
        let older = try endpoint { _ in FakeSpeechServer.json(404, ["error": "not found"]) }
        XCTAssertEqual(error { _ = try SpeechServerClient(endpoint: older, key: self.key).serverInfo() } as? SpeechServerError,
                       .serverError(status: 404, message: nil))
        XCTAssertEqual(SpeechServerPaths.infoAnswer(SpeechServerClient(endpoint: older, key: key)), .missing)
    }

    func testOnlyAConnectFailureBeforeAnyByteIsReportedAsNotSent() throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("vhp3-clip-\(UUID().uuidString).wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        let refused = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let limits = ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05)

        let hopping = SpeechServerClient(endpoint: refused, key: key, limits: limits)
        hopping.reportsUnsentFailures = true
        XCTAssertEqual(error { _ = try hopping.transcribe(audioFile: audio, budget: 3) } as? ServerRequestNotSent,
                       ServerRequestNotSent(error: .unreachable))
        let legacy = SpeechServerClient(endpoint: refused, key: key, limits: limits)
        XCTAssertEqual(error { _ = try legacy.transcribe(audioFile: audio, budget: 3) } as? SpeechServerError, .unreachable,
                       "#85's client sees exactly the error it always did")

        // The server read the whole request, then dropped it or went silent: never a hop.
        for answer in [FakeSpeechServer.Answer.close, .hang] {
            let address = try endpoint { _ in answer }
            let sent = SpeechServerClient(endpoint: address, key: key, limits: limits)
            sent.reportsUnsentFailures = true
            let failure = error { _ = try sent.transcribe(audioFile: audio, budget: 3) }
            XCTAssertNil(failure as? ServerRequestNotSent, "\(answer): \(String(describing: failure))")
            XCTAssertNotNil(failure as? SpeechServerError, "\(answer)")
        }
        servers.forEach { $0.stop() }

        // `403 network_closed` is answered before the server reads anything: a hop.
        let closed = try endpoint { _ in
            .reply(status: 403, contentType: "application/json",
                   body: Data(#"{"error":"network_closed","network":"lan","hint":"On the server run: voice-hub --yes network lan on"}"#.utf8))
        }
        let toClosed = SpeechServerClient(endpoint: closed, key: key, limits: limits)
        toClosed.reportsUnsentFailures = true
        XCTAssertEqual(error { _ = try toClosed.synthesize(ServerSpeechRequest(text: "Hi"), budget: 3) } as? ServerRequestNotSent,
                       ServerRequestNotSent(error: .networkClosed(network: "lan")))
    }

    func testOnlyFailuresThatCannotFollowAConnectionCountAsNotSent() {
        func url(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }
        for code in [NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                     NSURLErrorNotConnectedToInternet, -1022] {
            XCTAssertTrue(SpeechServerClient.failedBeforeSending(url(code), bytesSent: 0), "\(code)")
        }
        for code in [NSURLErrorNetworkConnectionLost, NSURLErrorBadServerResponse, NSURLErrorCancelled,
                     NSURLErrorCannotParseResponse] {
            XCTAssertFalse(SpeechServerClient.failedBeforeSending(url(code), bytesSent: 0), "\(code)")
        }
        XCTAssertFalse(SpeechServerClient.failedBeforeSending(url(NSURLErrorTimedOut), bytesSent: 19),
                       "a timeout after body bytes went out is never a hop")
        #if canImport(Darwin)
        XCTAssertTrue(SpeechServerClient.failedBeforeSending(url(NSURLErrorTimedOut), bytesSent: 0))
        #else
        XCTAssertFalse(SpeechServerClient.failedBeforeSending(url(NSURLErrorTimedOut), bytesSent: 0),
                       "corelibs does not count sent bytes: a timeout is never assumed unsent")
        #endif
        XCTAssertFalse(SpeechServerClient.failedBeforeSending(NSError(domain: "other", code: -1004), bytesSent: 0))
    }

    // MARK: Watcher decisions

    func testNetworkUpdatesAreDebouncedIntoOneRoundAndAWakeIsImmediate() {
        let lock = NSLock()
        var changes = 0
        // A wide debounce margin: the "still settling" read must not race a
        // busy test host (it flaked at 0.3 s with a 0.35 s burst).
        let watcher = ServerNetworkWatcher(debounce: 1.5, changed: { lock.lock(); changes += 1; lock.unlock() }, tick: {})
        for _ in 0..<5 {
            watcher.pathUpdated(primary: "en0")
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.1)
        lock.lock(); XCTAssertEqual(changes, 0, "still settling"); lock.unlock()
        Thread.sleep(forTimeInterval: 2.5)
        lock.lock(); XCTAssertEqual(changes, 1, "a burst of updates is one round"); lock.unlock()
        XCTAssertEqual(ServerNetworkWatcher.primaryInterface, "en0")
        watcher.woke()
        Thread.sleep(forTimeInterval: 0.2)
        lock.lock(); XCTAssertEqual(changes, 2, "a wake starts a round at once"); lock.unlock()
        XCTAssertEqual(ServerNetworkWatcher.tickInterval, 60)
    }

    func testTheEnvironmentIsTheFingerprintAndTailscalePresence() {
        let interfaces = [ServerLocalInterface(name: "en0", address: "198.51.100.23", prefixLength: 24, isIPv4: true),
                          ServerLocalInterface(name: "utun3", address: "100.64.0.9", prefixLength: 32, isIPv4: true)]
        XCTAssertEqual(ServerNetworkWatcher.currentEnvironment(interfaces: interfaces, primary: "en0"),
                       SpeechServerPaths.Environment(fingerprint: "en0|198.51.100.0/24", hasTailscale: true))
        XCTAssertEqual(ServerNetworkWatcher.currentEnvironment(interfaces: [], primary: nil),
                       SpeechServerPaths.Environment(fingerprint: nil, hasTailscale: false))
        // This machine's own interfaces read without failing (values depend on the host).
        _ = ServerLocalInterface.current()
    }

    // MARK: Source wiring (Mac-only code the Linux build does not run)

    private func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/VoiceCore/\(name)"), encoding: .utf8)
    }

    func testTheAppStartsTheWatcherAtLaunchOnly() throws {
        let delegate = try source("VoiceAppDelegate.swift")
        let launch = try XCTUnwrap(delegate.range(of: "func applicationDidFinishLaunching"))
        let start = try XCTUnwrap(delegate.range(of: "ServerNetworkWatcher.shared.start()"))
        XCTAssertTrue(launch.upperBound < start.lowerBound)
        XCTAssertEqual(delegate.components(separatedBy: "ServerNetworkWatcher.shared.start()").count, 2, "started once")
        // Reading the current environment (a static, pure helper) is fine; touching
        // the shared watcher instance (and so starting it) is not.
        for name in ["VoiceAppState.swift", "SpeechServersModel.swift", "RenderCheck.swift"] {
            XCTAssertFalse(try source(name).contains("ServerNetworkWatcher.shared"), "\(name) must not start it")
        }
    }

    func testTheWatcherFeedsTheSharedRoutersPathRules() throws {
        let watcher = try source("ServerNetworkWatcher.swift")
        for needle in ["NWPathMonitor()", "path.availableInterfaces.first?.name", "NSWorkspace.didWakeNotification",
                       "self?.woke()", "debounce: TimeInterval = ServerPathRules.networkChangeDebounce",
                       "repeating: Self.tickInterval", "SpeechServerRouter.shared.paths?.networkChanged()",
                       "SpeechServerRouter.shared.paths?.maintenance()"] {
            XCTAssertTrue(watcher.contains(needle), needle)
        }
        let router = try source("SpeechServerRouter.swift")
        for needle in ["paths: SpeechServerPaths(", "store: SpeechServerSettingsStore()",
                       "loadKey: { try? KeychainServerKeyStore.shared.loadKey(server: $0) }",
                       "dial: SpeechServerPaths.clientDial", "environment: { ServerNetworkWatcher.currentEnvironment() }"] {
            XCTAssertTrue(router.contains(needle), needle)
        }
        // Every write a round makes goes through the list's one owner (one transaction), never a raw defaults write.
        let paths = try source("SpeechServerPaths.swift")
        XCTAssertTrue(paths.contains("SpeechServerWriter.owner(of: store).perform("))
        for forbidden in ["defaults.set", ".save(settings)", "UserDefaults", "store.commit("] {
            XCTAssertFalse(paths.contains(forbidden), forbidden)
        }
    }
}

import Foundation
import XCTest
@testable import VoiceCore
import VoiceHubControl

/// The core control commands (vh-agent-cli spec §3 WP-A) without a running
/// app: the pure builders, and the router with no app state.
final class ControlCoreCommandTests: XCTestCase {
    private func apiError(_ args: JSONValue, body: Data = Data(), file: StaticString = #filePath,
                          line: UInt = #line) -> ControlError? {
        do {
            _ = try CoreControlCommands.apiRequest(args: args, body: body)
            XCTFail("expected a ControlError for \(args.encodedString())", file: file, line: line)
            return nil
        } catch let error as ControlError {
            return error
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    private func dispatch(_ cmd: String, args: JSONValue = [:]) -> ControlReplyRecorder {
        let recorder = ControlReplyRecorder()
        AppControlRouter.dispatch(ControlIncoming(request: ControlRequest(cmd: cmd, args: args), body: Data(),
                                                  peerUID: geteuid()),
                                  reply: recorder.replier(), appState: nil)
        // Handlers may hop to the main queue, so keep it turning while waiting.
        let deadline = Date().addingTimeInterval(5)
        var replied = false
        while !replied, Date() < deadline {
            replied = recorder.wait(timeout: 0.01)
            if !replied { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        XCTAssertTrue(replied, "\(cmd) never replied")
        return recorder
    }

    // MARK: - api request builder

    func testAPIRequestIsAControlCallerWithFilteredLowercaseHeaders() throws {
        let request = try CoreControlCommands.apiRequest(args: [
            "method": "post", "path": "/stt",
            "query": ["model": "large-v3", "language": "fr"],
            "headers": ["Content-Type": "audio/wav", "Accept": "application/json",
                        "Origin": "https://example.com", "HOST": "localhost:8788",
                        "Authorization": "Bearer secret", "X-Voice-Hub-Token": "secret"],
        ], body: Data("RIFF".utf8))
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/stt")
        XCTAssertEqual(request.query, ["model": "large-v3", "language": "fr"])
        XCTAssertEqual(request.headers, ["content-type": "audio/wav", "accept": "application/json"])
        XCTAssertEqual(request.body, Data("RIFF".utf8))
        XCTAssertEqual(request.caller, .control)

        let minimal = try CoreControlCommands.apiRequest(args: ["method": "GET", "path": "/health"], body: Data())
        XCTAssertEqual(minimal.query, [:])
        XCTAssertEqual(minimal.headers, [:])
        XCTAssertEqual(minimal.caller, .control)
    }

    func testAPIServesOnlyTheHTTPAPIRoutes() throws {
        let allowed: [(String, String)] = [
            ("POST", "/stt"), ("POST", "/tts"), ("POST", "/v1/audio/transcriptions"), ("POST", "/v1/audio/speech"),
            ("GET", "/health"), ("GET", "/server/info"), ("GET", "/voices"), ("GET", "/jobs"), ("GET", "/jobs/abc123"),
            ("GET", "/jobs/abc123/result"), ("GET", "/v1/models"), ("GET", "/v1/audio/voices"),
            ("GET", "/v1/audio/models"),
        ]
        for (method, path) in allowed {
            XCTAssertNoThrow(try CoreControlCommands.apiRequest(args: ["method": .string(method), "path": .string(path)],
                                                               body: Data()), "\(method) \(path)")
        }
        XCTAssertEqual(allowed.count, CoreControlCommands.apiRouteList.count)
        let denied: [(String, String)] = [
            ("GET", "/stt"), ("POST", "/health"), ("POST", "/jobs"), ("GET", "/admin"), ("GET", "/jobs/"),
            ("GET", "/jobs//result"), ("GET", "/jobs/a/b"), ("GET", "/jobs/a/result/x"), ("GET", "/settings"),
            ("GET", "/"), ("POST", "/v1/audio/translations"), ("GET", "/Health"), ("POST", "/server/info"),
            ("GET", "/server/info/x"),
        ]
        for (method, path) in denied {
            let error = apiError(["method": .string(method), "path": .string(path)])
            XCTAssertEqual(error?.code, .notFound, "\(method) \(path)")
            XCTAssertEqual(error?.details?["routes"]?.arrayValue?.count, CoreControlCommands.apiRouteList.count)
        }
    }

    func testAPIRefusesOtherMethodsAndMalformedArguments() {
        for method in ["DELETE", "PUT", "OPTIONS", "PATCH"] {
            XCTAssertEqual(apiError(["method": .string(method), "path": "/stt"])?.code, .invalidArgument, method)
        }
        let invalid: [JSONValue] = [
            ["path": "/health"],
            ["method": "GET"],
            ["method": "GET", "path": "health"],
            ["method": 1, "path": "/health"],
            ["method": "GET", "path": "/health?x=1"],
            ["method": "POST", "path": "/stt", "query": ["model": 3]],
            ["method": "POST", "path": "/stt", "query": "model=large-v3"],
            ["method": "POST", "path": "/stt", "headers": ["accept": true]],
            ["method": "POST", "path": "/stt", "headers": ["Accept": "a", "accept": "b"]],
            ["method": "POST", "path": "/stt", "headers": ["": "x"]],
        ]
        for args in invalid {
            XCTAssertEqual(apiError(args)?.code, .invalidArgument, args.encodedString())
        }
    }

    func testAPIBodyLimitFollowsTheHTTPServer() throws {
        let ttsLimit = VoiceModelsServer.maximumBodyBytes(for: "/tts")
        XCTAssertNoThrow(try CoreControlCommands.apiRequest(args: ["method": "POST", "path": "/tts"],
                                                           body: Data(count: ttsLimit)))
        XCTAssertEqual(apiError(["method": "POST", "path": "/tts"], body: Data(count: ttsLimit + 1))?.code,
                       .invalidArgument)
        XCTAssertEqual(apiError(["method": "GET", "path": "/health"], body: Data([1]))?.code, .invalidArgument)
        XCTAssertNoThrow(try CoreControlCommands.apiRequest(args: ["method": "POST", "path": "/stt"],
                                                           body: Data(count: 2 * 1024 * 1024)))
    }

    func testAPIResultCarriesStatusAndContentType() {
        let response = VoiceModelsServer.Response(status: 404, contentType: "application/json",
                                                  body: Data(#"{"error":"not found"}"#.utf8))
        XCTAssertEqual(CoreControlCommands.apiResult(response), ["status": 404, "content_type": "application/json"])
    }

    /// The completion of a synchronous job runs on the job queue's worker,
    /// which starts the next waiting job only once it returns. Writing the
    /// reply there would let a slow `voice-hub` reader stall the queue, so the
    /// write happens elsewhere and the completion returns at once.
    func testAPIReplyIsWrittenOffTheThreadThatFinishedTheRequest() throws {
        let request = try CoreControlCommands.apiRequest(args: ["method": "GET", "path": "/health"], body: Data())
        let readerReady = DispatchSemaphore(value: 0)
        let written = expectation(description: "reply written")
        let frame = Box<Data>(Data())
        let replier = ControlReplier(requestID: "r1", write: { data in
            readerReady.wait()          // a client that has not read yet
            frame.value.append(data)
            written.fulfill()
            return true
        }, close: {})
        let completionReturned = expectation(description: "completion returned")
        DispatchQueue.global().async {
            CoreControlCommands.forward(request, reply: replier) { _, respond in
                // As JobManager does: call the completion on its own thread.
                respond(VoiceModelsServer.Response(status: 200, contentType: "application/json",
                                                   body: Data(#"{"status":"ok"}"#.utf8)))
                completionReturned.fulfill()
            }
        }
        wait(for: [completionReturned], timeout: 2)   // would hang until the reader read
        readerReady.signal()
        wait(for: [written], timeout: 5)
        let text = String(decoding: frame.value, as: UTF8.self)
        XCTAssertTrue(text.contains(#""status":200"#), text)
        XCTAssertTrue(text.hasSuffix(#"{"status":"ok"}"#), text)
        XCTAssertTrue(replier.isFinished)
    }

    /// `api` calls handleServerRequest from the control socket's concurrent
    /// threads while the HTTP listener calls it from its own queue. The app's
    /// job manager is a lazy var (not thread-safe on first use), so `init`
    /// must create it on main before either can start.
    func testJobManagerIsCreatedInInitBeforeAnyCallerCanRaceIt() throws {
        let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: packageRoot.appendingPathComponent("Sources/VoiceCore/VoiceAppState.swift"))
        let initializerMarker = "\n    init("
        XCTAssertEqual(source.components(separatedBy: initializerMarker).count, 2,
                       "expected exactly one designated app-state initializer")
        let initStart = try XCTUnwrap(source.range(of: initializerMarker))
        let body = source[initStart.upperBound...]
        let initEnd = try XCTUnwrap(body.range(of: "\n    }\n"))
        let initBody = body[..<initEnd.lowerBound]
        let created = try XCTUnwrap(initBody.range(of: "_ = jobManager"), "init must create jobManager")
        let published = try XCTUnwrap(initBody.range(of: "VoiceAppState.shared = self"))
        let listener = try XCTUnwrap(initBody.range(of: "startModelsServer()"))
        XCTAssertLessThan(created.lowerBound, published.lowerBound)
        XCTAssertLessThan(created.lowerBound, listener.lowerBound)
        XCTAssertTrue(source.contains("lazy var jobManager = JobManager("))
    }

    func testAPIArgumentErrorsAreRepliedWithoutAppState() {
        let recorder = dispatch("api", args: ["method": "DELETE", "path": "/stt"])
        XCTAssertEqual(recorder.result?.error?.code, .invalidArgument)
        let valid = dispatch("api", args: ["method": "GET", "path": "/health"])
        XCTAssertEqual(valid.result?.error?.code, .internalError, "no app state: Voice Hub is shutting down")
    }

    // MARK: - languages

    func testLanguagesPayloadGroupsVoicesByLocaleInCatalogOrder() {
        func voice(_ id: String, _ locale: String, _ group: String) -> KokoroVoice {
            KokoroVoice(id: id, name: id, locale: locale, lang: locale.lowercased(), group: group,
                        gender: "female", served: true, unavailableReason: nil)
        }
        let voices = [voice("af_a", "en-US", "American English"), voice("bf_b", "en-GB", "British English"),
                      voice("af_c", "en-US", "American English"), voice("ff_d", "fr-FR", "French")]
        XCTAssertEqual(CoreControlCommands.languagesPayload(voices: voices).encodedString(),
                       #"{"dictation":[{"code":"auto","name":"Auto-detect"},{"code":"en","name":"English"},{"code":"fr","name":"French"},{"code":"es","name":"Spanish"}],"#
                       + #""speech":[{"locale":"en-US","name":"American English","voices":2},"#
                       + #"{"locale":"en-GB","name":"British English","voices":1},"#
                       + #"{"locale":"fr-FR","name":"French","voices":1}]}"#)
        XCTAssertEqual(CoreControlCommands.languagesPayload(voices: [])["speech"], [])
    }

    func testLanguagesCommandUsesTheInstalledCatalog() {
        let recorder = dispatch("languages")
        XCTAssertEqual(recorder.result?.ok, true)
        XCTAssertEqual(recorder.result?.result, CoreControlCommands.languagesPayload(voices: KokoroVoiceCatalog.available))
        let total = recorder.result?.result?["speech"]?.arrayValue?.compactMap { $0["voices"]?.intValue }.reduce(0, +)
        XCTAssertEqual(total, KokoroVoiceCatalog.available.count)
    }

    // MARK: - storage, update.check

    /// Settings' Storage figure: app support files, models left out.
    func testStorageCountsAppSupportButNotModels() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vh-storage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["", "Models", "whisper-runtime"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data(repeating: 1, count: 5_000).write(to: root.appendingPathComponent("transcript-history.json"))
        try Data(repeating: 2, count: 900_000).write(to: root.appendingPathComponent("Models/ggml-large-v3.bin"))
        try Data(repeating: 3, count: 800_000).write(to: root.appendingPathComponent("whisper-runtime/whisper-cli"))
        let payload = CoreControlCommands.storagePayload(root: root)
        XCTAssertEqual(payload["bytes"]?.intValue, Int(AppStorageUsage.bytes(at: root)))
        XCTAssertGreaterThanOrEqual(payload["bytes"]?.intValue ?? 0, 5_000)
        XCTAssertLessThan(payload["bytes"]?.intValue ?? .max, 800_000)
        XCTAssertEqual(payload["size"]?.stringValue,
                       ByteCountFormatter.string(fromByteCount: AppStorageUsage.bytes(at: root), countStyle: .file))
        XCTAssertEqual(payload["path"]?.stringValue, root.path)
        XCTAssertEqual(payload["excludes"], ["models", "whisper-runtime"])
        XCTAssertNotNil(dispatch("storage").result?.result?["bytes"]?.intValue, "works without the app state")
    }

    func testUpdateCheckAnswersEveryOutcome() throws {
        let page = URL(string: "https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0")!
        XCTAssertEqual(try CoreControlCommands.updatePayload(.upToDate(current: "1.6.43"), current: "1.6.43").encodedString(),
                       #"{"checked":true,"current":"1.6.43","message":"Voice Hub is up to date.","outcome":"up_to_date"}"#)
        XCTAssertEqual(try CoreControlCommands.updatePayload(.updateAvailable(version: "1.7.0", page: page), current: "1.6.43").encodedString(),
                       #"{"checked":true,"current":"1.6.43","latest":"1.7.0","message":"Version 1.7.0 is available.","outcome":"update_available","page":"https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0"}"#)
        XCTAssertEqual(try CoreControlCommands.updatePayload(.noPublishedRelease, current: "1.6.43")["outcome"], "no_published_release")
        XCTAssertThrowsError(try CoreControlCommands.updatePayload(.failed, current: "1.6.43")) { error in
            XCTAssertEqual((error as? ControlError)?.code, .failed)
        }
        XCTAssertEqual(CoreControlCommands.localBuildUpdatePayload(current: "1.6.43", bundleID: "com.example.voicehub").encodedString(),
                       #"{"bundle_id":"com.example.voicehub","checked":false,"current":"1.6.43","message":"This is a local build. It is updated from source, not from GitHub releases.","outcome":"local_build"}"#)
    }

    /// GitHub is asked only by the public build, and only when the command runs.
    func testUpdateCheckContactsGitHubOnlyFromThePublicBuild() {
        let savedPublic = CoreControlCommands.isPublicBuild, savedAsk = CoreControlCommands.askGitHub
        defer { CoreControlCommands.isPublicBuild = savedPublic; CoreControlCommands.askGitHub = savedAsk }
        var asked = 0
        CoreControlCommands.isPublicBuild = { false }
        CoreControlCommands.askGitHub = { _, completion in asked += 1; completion(.noPublishedRelease) }
        let local = dispatch("update.check").result
        XCTAssertEqual(local?.result?["outcome"], "local_build")
        XCTAssertEqual(local?.result?["checked"], false)
        XCTAssertEqual(asked, 0, "a local build never contacts GitHub")

        CoreControlCommands.isPublicBuild = { true }
        XCTAssertEqual(dispatch("update.check").result?.result?["outcome"], "no_published_release")
        XCTAssertEqual(asked, 1)
        CoreControlCommands.askGitHub = { _, completion in asked += 1; DispatchQueue.main.async { completion(.failed) } }
        XCTAssertEqual(dispatch("update.check").result?.error?.code, .failed)
        XCTAssertEqual(asked, 2)
    }

    // MARK: - router, app.info, status

    /// #103: every `servers.*` is routed; on Linux (no list, no Keychain, no
    /// Bonjour) each one says it is Mac-only, before reading anything.
    func testEveryServersCommandIsRouted() {
        XCTAssertTrue(Set(ControlServers.commands).isSubset(of: Set(AppControlRouter.commandNames)))
        #if os(Linux)
        for cmd in ControlServers.commands {
            let error = dispatch(cmd, args: ["server": "1", "code": "K7QM2XFD", "confirm": true]).result?.error
            XCTAssertEqual(error?.code, .unavailable, cmd)
            XCTAssertEqual(error?.message, ControlServers.macOnly.message, cmd)
            XCTAssertFalse(error?.message.contains("K7QM") ?? true)
        }
        #endif
    }

    func testUnknownCommandListsTheAvailableOnes() {
        let recorder = dispatch("no.such.command")
        let error = recorder.result?.error
        XCTAssertEqual(error?.code, .unknownCommand)
        let available = Set(error?.details?["available"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        XCTAssertTrue(Set(["app.info", "app.quit", "status", "languages", "api"]).isSubset(of: available), "\(available)")
        XCTAssertEqual(available, Set(AppControlRouter.commandNames))
    }

    func testAppInfo() {
        let payload = CoreControlCommands.appInfoPayload(
            info: ["CFBundleShortVersionString": "1.6.43", "CFBundleVersion": "1.6.43"],
            bundleID: "com.example.voicehub", pid: 4242)
        XCTAssertEqual(payload.encodedString(),
                       #"{"app":"Voice Hub","build":"1.6.43","bundle_id":"com.example.voicehub","control_protocol":1,"pid":4242,"version":"1.6.43"}"#)
        let bare = CoreControlCommands.appInfoPayload(info: nil, bundleID: nil, pid: 1)
        XCTAssertEqual(bare["version"], .null)
        XCTAssertEqual(bare["bundle_id"], .null)

        let recorder = dispatch("app.info")
        XCTAssertEqual(recorder.result?.result?["pid"]?.intValue, Int(getpid()))
        XCTAssertEqual(recorder.result?.result?["control_protocol"], 1)
        XCTAssertEqual(recorder.result?.result?["app"], "Voice Hub")
    }

    func testStatusPayloadShape() {
        let status = CoreStatus(
            version: "1.6.43", build: "1.6.43", pid: 42,
            enabled: ModelEnabledState(whisper: true, kokoro: true, piper: false),
            ready: ["whisper": true, "kokoro": true, "piper": false],
            sttModel: "large-v3", sttModelInstalled: false, sttLanguage: "fr", ttsEngine: .kokoro,
            kokoroVoice: "Emma", piperVoice: nil, sttState: .transcribing,
            queued: 2, held: 1, failed: 1, shortcut: "F16", shortcutRegistered: true,
            playback: .playing, network: ["api": ["enabled": false]])
        XCTAssertEqual(status.json.encodedString(),
                       #"{"app":{"build":"1.6.43","pid":42,"version":"1.6.43"},"#
                       + #""dictation":{"failed":1,"held":1,"queued":2,"shortcut":"F16","shortcut_registered":true,"state":"transcribing"},"#
                       + #""engines":{"kokoro":{"enabled":true,"ready":true,"selected":true,"voice":"Emma"},"#
                       + #""piper":{"enabled":false,"ready":false,"selected":false,"voice":null},"#
                       + #""whisper":{"enabled":true,"language":"fr","model":"large-v3","model_installed":false,"ready":false}},"#
                       + #""network":{"api":{"enabled":false}},"playback":"playing"}"#)
        // Another Whisper model on disk is not enough: the selected one must be.
        var installed = status
        installed.sttModelInstalled = true
        XCTAssertEqual(installed.json["engines"]?["whisper"]?["ready"], true)
        installed.ready["whisper"] = false
        XCTAssertEqual(installed.json["engines"]?["whisper"]?["ready"], false, "Whisper off or no whisper-cli")
        XCTAssertEqual(CoreStatus.name(STTState.idle), "idle")
        XCTAssertEqual(CoreStatus.name(STTState.recording), "recording")
        XCTAssertEqual(CoreStatus.name(PlaybackState.generating), "generating")
        XCTAssertEqual(CoreStatus.name(PlaybackState.paused), "paused")
    }

    func testJobCounts() {
        let counts = CoreStatus.jobCounts([
            (.queued, false), (.transcribing, false), (.ready, true), (.ready, false),
            (.failed, false), (.failed, false), (.delivered, false), (.cancelled, false),
        ])
        XCTAssertEqual(counts.queued, 2)
        XCTAssertEqual(counts.held, 1)
        XCTAssertEqual(counts.failed, 2)
    }

    func testStatusWithoutAppStateRepliesInternal() {
        let recorder = dispatch("status")
        XCTAssertEqual(recorder.result?.error?.code, .internalError)
    }

    // MARK: - service

    /// The router behind a real control socket, the way AppControlService
    /// wires it (no app state, so only commands that do not need it).
    func testRouterAnswersOverARealSocket() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhc-" + UUID().uuidString.prefix(8).lowercased()).path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = AppControlService.socketPath(environment: [:], appSupportDir: root)
        XCTAssertTrue(ControlEndpoint.fits(path))
        let server = ControlServer(socketPath: path) { incoming, reply in
            AppControlRouter.dispatch(incoming, reply: reply, appState: nil)
        }
        try server.start()
        defer { server.stop() }
        let client = ControlClient(socketPath: path)

        let info = try client.send(ControlRequest(cmd: "app.info"), body: nil, timeout: 5) { _ in }
        XCTAssertEqual(info.result["pid"]?.intValue, Int(getpid()))
        let languages = try client.send(ControlRequest(cmd: "languages"), body: nil, timeout: 5) { _ in }
        XCTAssertEqual(languages.result["dictation"]?.arrayValue?.count, 4)
        do {
            _ = try client.send(ControlRequest(cmd: "nope"), body: nil, timeout: 5) { _ in }
            XCTFail("expected unknown_command")
        } catch let error as ControlError {
            XCTAssertEqual(error.code, .unknownCommand)
            XCTAssertEqual(error.code.exitCode, .usage)
        }
        do {
            _ = try client.send(ControlRequest(cmd: "api", args: ["method": "GET", "path": "/settings"]),
                                body: nil, timeout: 5) { _ in }
            XCTFail("expected not_found")
        } catch let error as ControlError {
            XCTAssertEqual(error.code, .notFound)
        }
    }

    func testControlSocketPathResolution() {
        XCTAssertEqual(AppControlService.socketPath(environment: [:], appSupportDir: "/tmp/vh"),
                       "/tmp/vh/control/voicehub.sock")
        XCTAssertEqual(AppControlService.socketPath(environment: ["VOICEHUB_CONTROL_SOCKET": "/tmp/x.sock"],
                                                    appSupportDir: "/tmp/vh"), "/tmp/x.sock")
        XCTAssertEqual(AppControlService.socketPath(environment: ["VOICEHUB_CONTROL_SOCKET": ""],
                                                    appSupportDir: "/tmp/vh"), "/tmp/vh/control/voicehub.sock")
    }

    func testQuitIsRefusedOnlyWhileRecording() {
        let refused = CoreControlCommands.quitRefusal(isRecording: true)
        XCTAssertEqual(refused?.code, .busy)
        XCTAssertEqual(refused?.hint, "Stop it first with voice-hub dictation stop (or discard it with voice-hub dictation cancel --yes), then quit.")
        XCTAssertNil(CoreControlCommands.quitRefusal(isRecording: false))
    }
}

/// A value shared between the test thread and a reply thread.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

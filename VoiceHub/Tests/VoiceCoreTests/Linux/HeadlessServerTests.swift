#if os(Linux)
import Foundation
import Glibc
import PosixNetwork
import VoiceCoreTestIsolation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// The Linux-only parts of the headless server: settings, data folder,
/// the PCM silence-tail trim, the POSIX listener shim and the control
/// channel's command table. Temporary folders only; never the user's data.
final class HeadlessServerTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhl-" + UUID().uuidString.prefix(8).lowercased()).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Settings and data folder

    func testFreshSettingsServeLoopbackOnlyWithoutRequiringALocalKey() {
        let resolved = HeadlessServerSettings().resolved(environment: [:])
        XCTAssertTrue(resolved.enabled)
        XCTAssertEqual(resolved.scope, .loopback)
        XCTAssertEqual(resolved.port, 8788)
        XCTAssertFalse(resolved.requireKeyLocal)
    }

    func testSettingsFileAndEnvironmentOverrides() throws {
        let json = #"{"lan": true, "tailscale": false, "port": 9000, "require_key_local": true, "enabled": false}"#
        try json.write(toFile: root + "/" + HeadlessServerSettings.fileName, atomically: true, encoding: .utf8)
        let settings = HeadlessServerSettings.load(appSupportDir: root)
        let fromFile = settings.resolved(environment: [:])
        XCTAssertFalse(fromFile.enabled)
        XCTAssertEqual(fromFile.scope, .lanOnly)
        XCTAssertEqual(fromFile.port, 9000)
        XCTAssertTrue(fromFile.requireKeyLocal)
        let overridden = settings.resolved(environment: [
            "VOICEHUB_SERVER_ENABLED": "1", "VOICEHUB_SERVER_BIND": "loopback", "VOICEHUB_SERVER_PORT": "80",
        ])
        XCTAssertTrue(overridden.enabled)
        XCTAssertEqual(overridden.scope, .loopback)
        XCTAssertEqual(overridden.port, 1024, "ports are clamped exactly as on macOS")
    }

    func testSettingsUpdateRewritesOnlyTheChangedKey() throws {
        try #"{"port": 9000, "require_key_local": true}"#
            .write(toFile: root + "/" + HeadlessServerSettings.fileName, atomically: true, encoding: .utf8)
        try HeadlessServerSettings.update(appSupportDir: root) { $0.lan = true }
        let saved = HeadlessServerSettings.load(appSupportDir: root)
        XCTAssertEqual(saved, HeadlessServerSettings(enabled: nil, lan: true, tailscale: nil, port: 9000, requireKeyLocal: true))
        XCTAssertEqual(saved.resolved(environment: [:]).scope, .lanOnly)
    }

    /// Linux keeps only the settings that change what the server does.
    func testLinuxSettingsAreTheServerSettings() {
        XCTAssertEqual(SettingsRegistry.keys, [
            "stt.model", "stt.language", "engines.whisper", "engines.kokoro", "engines.piper",
            "network.api", "network.lan", "network.tailscale", "network.port", "network.require_key_local",
        ])
        XCTAssertNotNil(AppControlRouter.handlers["settings.set"])
        XCTAssertNotNil(AppControlRouter.handlers["models.install"])
        XCTAssertNotNil(AppControlRouter.handlers["doctor"])
        XCTAssertNil(AppControlRouter.handlers["audio.devices"])
    }

    func testUnreadableSettingsFallBackToDefaults() throws {
        try "{not json".write(toFile: root + "/" + HeadlessServerSettings.fileName, atomically: true, encoding: .utf8)
        XCTAssertEqual(HeadlessServerSettings.load(appSupportDir: root), HeadlessServerSettings())
    }

    func testLinuxDataFolderFollowsXDG() {
        XCTAssertEqual(Paths.linuxDataDir(environment: [:], home: "/srv/u"), "/srv/u/.local/share/voicehub")
        XCTAssertEqual(Paths.linuxDataDir(environment: ["XDG_DATA_HOME": "/data/x"], home: "/srv/u"), "/data/x/voicehub")
        XCTAssertEqual(Paths.linuxDataDir(environment: ["XDG_DATA_HOME": "relative"], home: "/srv/u"),
                       "/srv/u/.local/share/voicehub", "a relative XDG_DATA_HOME is ignored")
    }

    /// `swift test` must never read or write the live server's data folder
    /// (issue #40): VoiceCoreTestIsolation gives this runner its own folder
    /// before any `Paths` static is read, and every data path follows it.
    func testTheSuiteRunsInATemporaryDataFolder() throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = try XCTUnwrap(environment["VOICEHUB_APP_SUPPORT_DIR"], "the runner always has an override")
        XCTAssertFalse(folder.isEmpty)
        XCTAssertEqual(Paths.appSupportDir, folder)
        var withoutOverride = environment
        withoutOverride["VOICEHUB_APP_SUPPORT_DIR"] = nil
        XCTAssertNotEqual(Paths.appSupportDir, Paths.linuxDataDir(environment: withoutOverride, home: Paths.home),
                          "never the real data folder")
        if let made = voicehub_test_isolated_data_dir() {
            XCTAssertEqual(Paths.appSupportDir, String(cString: made))
            XCTAssertTrue(URL(fileURLWithPath: Paths.appSupportDir).lastPathComponent.hasPrefix("voicehub-tests-"))
        }
        if environment["VOICEHUB_DIAGNOSTIC_LOG"] == nil {
            XCTAssertEqual(Paths.diagnosticLog, folder + "/Diagnostics/voicehub.log")
        }
        if environment["VOICEHUB_MODELS_ROOT"] == nil { XCTAssertEqual(Paths.modelsRoot, folder + "/Models") }
        XCTAssertEqual(Services.logPath, Paths.diagnosticLog)
        XCTAssertEqual(APIKeyStore.defaultURL.path, folder + "/api-keys.json")
    }

    // MARK: Digital-silence tail (PCM)

    private func wav16(rate: Int, channels: Int, frames: [[Int16]]) -> Data {
        var samples = Data()
        for frame in frames { for value in frame { withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) } } }
        return wavHeader(tag: 1, rate: rate, channels: channels, bits: 16, dataBytes: samples.count) + samples
    }

    private func wavHeader(tag: UInt16, rate: Int, channels: Int, bits: Int, dataBytes: Int) -> Data {
        var d = Data("RIFF".utf8)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        u32(36 + dataBytes)
        d.append(Data("WAVEfmt ".utf8))
        u32(16); u16(Int(tag)); u16(channels); u32(rate); u32(rate * channels * bits / 8); u16(channels * bits / 8); u16(bits)
        d.append(Data("data".utf8))
        u32(dataBytes)
        return d
    }

    func testSilenceTailTrimKeepsSpeechPlusOneSecond() throws {
        let rate = 100
        let speech = (0..<50).map { [Int16($0 % 7 == 3 ? 0 : 1000), 0] }  // stereo; frame 49 is nonzero
        let silence = [[Int16]](repeating: [0, 0], count: 300)
        let input = URL(fileURLWithPath: root + "/in.wav"), output = URL(fileURLWithPath: root + "/out.wav")
        try wav16(rate: rate, channels: 2, frames: speech + silence).write(to: input)
        XCTAssertTrue(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output))
        let trimmed = try Data(contentsOf: output)
        let layout = try XCTUnwrap(DigitalSilenceTail.parse(trimmed))
        XCTAssertEqual(layout.dataBytes / layout.bytesPerFrame, 49 + 1 + rate, "last nonzero frame + 1 s padding")
        XCTAssertEqual(trimmed.count, 44 + (49 + 1 + rate) * 4)
        XCTAssertEqual(trimmed.prefix(44 + 50 * 4), try Data(contentsOf: input).prefix(44 + 50 * 4).withRIFFSizes(of: trimmed))
    }

    func testSilenceTailLeavesShortTailsAllZeroAndUnknownFormatsAlone() throws {
        let input = URL(fileURLWithPath: root + "/in.wav"), output = URL(fileURLWithPath: root + "/out.wav")
        try wav16(rate: 100, channels: 1, frames: [[5]] + [[Int16]](repeating: [0], count: 100)).write(to: input)
        XCTAssertFalse(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output), "one second is kept")
        try wav16(rate: 100, channels: 1, frames: [[Int16]](repeating: [0], count: 500)).write(to: input)
        XCTAssertFalse(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output), "all-zero input is not trimmed")
        try (wavHeader(tag: 1, rate: 100, channels: 1, bits: 24, dataBytes: 300) + Data(count: 300)).write(to: input)
        XCTAssertFalse(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output), "unsupported format")
        try Data("not a wav".utf8).write(to: input)
        XCTAssertFalse(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testSilenceTailTreatsNegativeZeroFloatAsSilence() throws {
        var samples = Data()
        let values: [Float] = [0.25] + [Float](repeating: -0.0, count: 250)
        for value in values { withUnsafeBytes(of: value.bitPattern.littleEndian) { samples.append(contentsOf: $0) } }
        let input = URL(fileURLWithPath: root + "/in.wav"), output = URL(fileURLWithPath: root + "/out.wav")
        try (wavHeader(tag: 3, rate: 100, channels: 1, bits: 32, dataBytes: samples.count) + samples).write(to: input)
        XCTAssertTrue(try DigitalSilenceTail.writeTrimmedCopy(input: input, output: output))
        let layout = try XCTUnwrap(DigitalSilenceTail.parse(try Data(contentsOf: output)))
        XCTAssertEqual(layout.dataBytes / layout.bytesPerFrame, 1 + 100)
    }

    // MARK: Engine launches

    /// Dispatch workers block SIGTERM; an engine started from one must still
    /// be stoppable (cancel, deadlines). Regression for Foundation on Linux.
    func testEnginesStartedFromDispatchWorkersCanBeTerminated() throws {
        let finished = expectation(description: "terminated")
        var status: (Int32, Process.TerminationReason)?
        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            do { try ProcessLaunch.run(process) } catch { XCTFail("\(error)"); finished.fulfill(); return }
            Thread.sleep(forTimeInterval: 0.2)
            process.terminate()
            process.waitUntilExit()
            status = (process.terminationStatus, process.terminationReason)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(status?.0, SIGTERM)
        XCTAssertEqual(status?.1, .uncaughtSignal)
    }

    // MARK: POSIX listener shim

    func testListenerReportsItsPortAndRefusesAPortInUse() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        let first = try NWListener(using: parameters)
        let ready = expectation(description: "ready")
        first.stateUpdateHandler = { if $0 == .ready { ready.fulfill() } }
        first.start(queue: DispatchQueue(label: "test.listener.1"))
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(first.port)
        XCTAssertGreaterThan(port.rawValue, 0)
        defer { first.cancel() }

        let taken = NWParameters.tcp
        taken.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: port)
        let second = try NWListener(using: taken)
        let failed = expectation(description: "failed")
        second.stateUpdateHandler = { if $0 == .failed(.posix(.EADDRINUSE)) { failed.fulfill() } }
        second.start(queue: DispatchQueue(label: "test.listener.2"))
        wait(for: [failed], timeout: NWListener.addressInUseWaitSeconds + 5)
    }

    func testIPv4MappedPeersAreReportedAsIPv4() {
        XCTAssertEqual(NWEndpoint.Host("100.101.102.103"), .ipv4(IPv4Address("100.101.102.103")!))
        XCTAssertEqual(NWEndpoint.Host("2001:db8::1").debugDescription, "2001:db8::1")
        XCTAssertEqual(ClientNetworkKind.classify("::ffff:100.64.0.1"), .tailscale)
    }

    // MARK: Control channel

    private final class Reply: @unchecked Sendable {
        var value: Result<ControlReply, Error>?
    }

    /// One control request, sent from a background thread while the test
    /// thread runs the main queue (control commands touch the hub there).
    private func control(_ path: String, _ cmd: String, _ args: JSONValue = [:], body: Data? = nil) throws -> ControlReply {
        let box = Reply()
        let done = expectation(description: cmd)
        DispatchQueue.global().async {
            box.value = Result { try ControlClient(socketPath: path).send(ControlRequest(cmd: cmd, args: args), body: body,
                                                                           timeout: 10) { _ in } }
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        return try XCTUnwrap(box.value).get()
    }

    func testControlChannelServesStatusKeysAndTheAPIPassThrough() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let hub = HeadlessVoiceHub(environment: [:], settings: HeadlessServerSettings(enabled: false), apiKeys: store)
        let path = root + "/control/voicehub.sock"
        XCTAssertTrue(ControlEndpoint.fits(path))
        let server = ControlServer(socketPath: path) { [weak hub] incoming, reply in
            AppControlRouter.dispatch(incoming, reply: reply, appState: hub)
        }
        try server.start()
        defer { server.stop() }

        let status = try control(path, "status")
        XCTAssertEqual(status.result["dictation"]?["state"]?.stringValue, "idle")
        XCTAssertEqual(status.result["network"]?["api"]?["enabled"]?.boolValue, false)

        let created = try control(path, "keys.create", ["name": "studio-mac", "scopes": ["stt"], "confirm": true])
        let secret = try XCTUnwrap(created.result["secret"]?.stringValue)
        XCTAssertTrue(secret.hasPrefix("vhk_"))
        let listed = try control(path, "keys.list")
        let listedText = String(decoding: try JSONEncoder().encode(listed.result), as: UTF8.self)
        XCTAssertTrue(listedText.contains("studio-mac"))
        XCTAssertFalse(listedText.contains(secret), "listings never contain the secret")
        let attributes = try FileManager.default.attributesOfItem(atPath: root + "/api-keys.json")
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let health = try control(path, "api", ["method": "GET", "path": "/health"])
        XCTAssertEqual(health.result["status"]?.intValue, 200)
        let healthBody = try JSONSerialization.jsonObject(with: health.body) as? [String: Any]
        XCTAssertEqual(healthBody?["status"] as? String, "ok")
        // Issue #80: the server's own name, the default name a client gives it.
        XCTAssertEqual(healthBody?["name"] as? String, ServerIdentity.current)

        XCTAssertThrowsError(try control(path, "dictation.start")) { error in
            XCTAssertEqual((error as? ControlError)?.code, .unknownCommand)
        }
    }
}

/// Issue #80: what a speech server says about itself, and the answers its
/// `POST /stt` gives to an empty body once the key was accepted. A client's
/// Connect check sends exactly that to learn whether its token has the
/// `stt` scope without sending audio (`SpeechServerClient.checkTranscriptionAccess`).
final class SpeechServerSideTests: XCTestCase {
    func testTheReportedNameIsTheConfiguredOneOrTheShortHostName() {
        XCTAssertEqual(ServerIdentity.name(environment: ["VOICEHUB_SERVER_NAME": "  Studio\nLinux  "], hostName: { "ignored" }),
                       "Studio Linux")
        XCTAssertEqual(ServerIdentity.name(environment: [:], hostName: { "studio.example.lan" }), "studio")
        XCTAssertEqual(ServerIdentity.name(environment: ["VOICEHUB_SERVER_NAME": " "], hostName: { "studio" }), "studio")
        XCTAssertNil(ServerIdentity.name(environment: [:], hostName: { nil }))
        XCTAssertNil(ServerIdentity.name(environment: [:], hostName: { ".local" }))
        let long = String(repeating: "n", count: 100)
        XCTAssertEqual(ServerIdentity.name(environment: ["VOICEHUB_SERVER_NAME": long], hostName: { nil })?.count,
                       ServerIdentity.maximumLength)
        XCTAssertEqual(ServerIdentity.clean("a\u{0}b\tc"), "a b c")
    }

    /// The handler behind the listener (the listener has already accepted the
    /// key from the headers). An empty body makes no job.
    func testAnEmptyTranscriptionRequestIsRefusedWithoutAJob() throws {
        let hub = HeadlessVoiceHub(environment: [:], settings: HeadlessServerSettings(enabled: false),
                                   apiKeys: APIKeyStore(url: FileManager.default.temporaryDirectory
                                       .appendingPathComponent("vhk-\(UUID().uuidString).json")))
        let request = VoiceModelsServer.Request(method: "POST", path: "/stt", query: [:],
                                                headers: ["content-type": "application/octet-stream"], body: Data())
        let answered = expectation(description: "answer")
        var response: VoiceModelsServer.Response?
        hub.handleServerRequest(request) { response = $0; answered.fulfill() }
        wait(for: [answered], timeout: 5)
        let reply = try XCTUnwrap(response)
        let body = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        // Whisper switched off answers 503 "whisper disabled"; on, 400 "empty body".
        let pair = (reply.status, body?["error"] as? String)
        XCTAssertTrue(pair == (400, "empty body") || pair == (503, "whisper disabled"), "\(pair)")
        XCTAssertEqual(hub.jobManager.summary()["tracked"] as? Int, 0, "no job was made")
    }
}

private extension Data {
    /// `self` with the RIFF and data sizes copied from `other`, so a header
    /// comparison ignores only the two length fields the trim rewrites.
    func withRIFFSizes(of other: Data) -> Data {
        var copy = self
        copy.replaceSubrange(4..<8, with: other[4..<8])
        copy.replaceSubrange(40..<44, with: other[40..<44])
        return copy
    }
}
#endif

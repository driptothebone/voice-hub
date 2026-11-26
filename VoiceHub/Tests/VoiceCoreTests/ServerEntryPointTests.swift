import XCTest
@testable import VoiceCore

/// server routing at the app's entry points (issue #52, review pass 1): a healthy
/// server is reached with no local model or runtime, a failed one reports the
/// missing backup, the saved Speed is kept on server speech, and a fallback uses
/// the request's own engine and voice. Foundation only; the wiring in
/// `VoiceAppState` that calls these decisions is checked on the Mac.
final class ServerEntryPointTests: XCTestCase {
    private var server: FakeSpeechServer?

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    /// A real (silent) 16-bit mono WAV, not a RIFF-prefixed string.
    private static func wav(seconds: Double = 0.1, rate: Int = 16_000) -> Data {
        let samples = Int(Double(rate) * seconds)
        let dataBytes = samples * 2
        var out = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; out.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; out.append(Data(bytes: &x, count: 2)) }
        out.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        out.append(contentsOf: Array("WAVE".utf8)); out.append(contentsOf: Array("fmt ".utf8))
        u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        out.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        out.append(Data(count: dataBytes))
        return out
    }

    private func router(healthy: Bool, selected: Bool = true) throws -> SpeechServerRouter {
        let speech = Self.wav()
        let endpoint: ServerEndpoint
        if healthy {
            let fake = try FakeSpeechServer { request in
                switch (request.method, request.path) {
                case ("POST", "/tts"): return FakeSpeechServer.json(202, ["id": "job-1", "state": "queued"])
                case ("GET", "/jobs/job-1"): return FakeSpeechServer.json(200, ["id": "job-1", "state": "done"])
                default: return .reply(status: 200, contentType: "audio/wav", body: speech)
                }
            }
            server = fake
            endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
        } else {
            endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        }
        return SpeechServerRouter(
            isSelected: { selected },
            makeClient: {
                SpeechServerClient(endpoint: endpoint, key: "vhk_test0001_fakeSecretForTestsOnly0123456789",
                               limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05))
            },
            log: nil, budget: ServerRoutingBudget(sttBase: 2, sttPerAudioSecond: 0, ttsBase: 2, ttsPerCharacter: 0))
    }

    private func request(_ engine: TTSEngine, voice: ResolvedReadAloudVoice? = nil, speed: Double = 1.0,
                         device: String = "") -> ReadAloudSnapshot {
        ReadAloudSnapshot(engine: engine, voice: voice, speed: speed, outputDeviceUID: device)
    }

    // MARK: 1. Entry points: a server request is possible without a local backup

    func testWhisperIsUsableWithoutAModelOnlyWhenTheServerIsSelected() {
        XCTAssertTrue(ServerEntryGates.whisperUsable(switchOn: true, hasLocalModel: false, routesToServer: true))
        XCTAssertTrue(ServerEntryGates.whisperUsable(switchOn: true, hasLocalModel: true, routesToServer: false))
        XCTAssertFalse(ServerEntryGates.whisperUsable(switchOn: true, hasLocalModel: false, routesToServer: false),
                       "this Mac alone still needs a model")
        XCTAssertFalse(ServerEntryGates.whisperUsable(switchOn: false, hasLocalModel: true, routesToServer: true),
                       "the engine-off switch still refuses")
        XCTAssertFalse(ServerEntryGates.whisperUsable(switchOn: false, hasLocalModel: false, routesToServer: true))
    }

    func testRecordingIsAllowedWithoutTheSelectedModelOnlyOnTheServer() {
        XCTAssertTrue(ServerEntryGates.selectedModelAvailable(installedHere: false, routesToServer: true))
        XCTAssertTrue(ServerEntryGates.selectedModelAvailable(installedHere: true, routesToServer: false))
        XCTAssertFalse(ServerEntryGates.selectedModelAvailable(installedHere: false, routesToServer: false))
    }

    func testSpeakWithKokoroNeedsTheDownloadOnlyOnThisMac() {
        XCTAssertTrue(ServerEntryGates.kokoroMayStart(installedHere: false, routesToServer: true))
        XCTAssertTrue(ServerEntryGates.kokoroMayStart(installedHere: true, routesToServer: false))
        XCTAssertFalse(ServerEntryGates.kokoroMayStart(installedHere: false, routesToServer: false))
    }

    func testPiperVoiceValidationStaysStrictAndOnlyAddsTheOneVoiceForTheServer() {
        let id = "en_US-ljspeech-high"
        XCTAssertEqual(ServerEntryGates.piperVoicesForValidation(installed: [], routesToServer: true, defaultVoice: id), [id])
        XCTAssertEqual(ServerEntryGates.piperVoicesForValidation(installed: [], routesToServer: false, defaultVoice: id), [])
        XCTAssertEqual(ServerEntryGates.piperVoicesForValidation(installed: [id], routesToServer: true, defaultVoice: id), [id])
        XCTAssertEqual(ServerEntryGates.piperVoicesForValidation(installed: ["a-voice"], routesToServer: true, defaultVoice: id),
                       ["a-voice", id])
        // An unknown id is still unknown through the lookup that /tts, `speak` and Speak use.
        let known = ServerEntryGates.piperVoicesForValidation(installed: [], routesToServer: true, defaultVoice: id)
        XCTAssertEqual(ReadAloudVoices.lookup(id, engine: .piper, piperVoices: known),
                       .found(ResolvedReadAloudVoice(stored: id, synthesis: id)))
        XCTAssertEqual(ReadAloudVoices.lookup("other-voice", engine: .piper, piperVoices: known), .unknown)
    }

    func testPiperBackupNeedsTheVoiceAndTheRuntime() {
        XCTAssertTrue(ServerEntryGates.piperBackupInstalled(voiceInstalled: true, runtimeInstalled: true))
        XCTAssertFalse(ServerEntryGates.piperBackupInstalled(voiceInstalled: true, runtimeInstalled: false))
        XCTAssertFalse(ServerEntryGates.piperBackupInstalled(voiceInstalled: false, runtimeInstalled: true))
    }

    func testAHealthyServerIsContactedWithNoLocalModelOrRuntime() throws {
        // The entry-point gates let the request through, then the router reaches the server.
        XCTAssertTrue(ServerEntryGates.kokoroMayStart(installedHere: false, routesToServer: true))
        let gx = try router(healthy: true)
        var local = false
        let action = ServerReadAloud.run(
            snapshot: request(.kokoro, voice: ResolvedReadAloudVoice(stored: "River", synthesis: "af_river")),
            synthesize: { snapshot in
                ServerRouting.synthesizeWav(text: "Hello", engine: .kokoro, voice: snapshot.voice?.stored,
                                        source: .readAloud, localAvailable: false, router: gx)
            },
            backupInstalled: { _ in local = true; return false })
        guard case .play(let audio, _) = action else { return XCTFail("expected server speech, got \(action)") }
        XCTAssertEqual(audio, Self.wav())
        XCTAssertFalse(local, "the backup is not even looked at when the server answers")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: try XCTUnwrap(server?.requests.first).body) as? [String: Any])
        XCTAssertEqual(body["engine"] as? String, "kokoro")
        XCTAssertEqual(body["voice"] as? String, "River")
    }

    func testAFailedServerWithNoBackupReportsTheMissingBackupForBothEngines() throws {
        let gx = try router(healthy: false)
        for engine in [TTSEngine.kokoro, .piper] {
            let action = ServerReadAloud.run(
                snapshot: request(engine),
                synthesize: { snapshot in
                    ServerRouting.synthesizeWav(text: "Hello", engine: snapshot.engine == .kokoro ? .kokoro : .piper,
                                            voice: nil, source: .readAloud, localAvailable: false, router: gx)
                },
                backupInstalled: { _ in false })
            XCTAssertEqual(action, .backupMissing(request(engine)), "\(engine)")
        }
    }

    func testAFailedServerWithABackupReadsOnThisMac() throws {
        let gx = try router(healthy: false)
        let action = ServerReadAloud.run(
            snapshot: request(.piper),
            synthesize: { _ in
                ServerRouting.synthesizeWav(text: "Hello", engine: .piper, voice: nil, source: .readAloud,
                                        localAvailable: true, router: gx)
            },
            backupInstalled: { _ in true })
        XCTAssertEqual(action, .readLocally(request(.piper)))
    }

    func testACancelledRequestIsNotReadLocally() {
        let action = ServerReadAloud.run(snapshot: request(.kokoro), synthesize: { _ in .cancelled },
                                     backupInstalled: { _ in true })
        XCTAssertEqual(action, .cancelled)
    }

    // MARK: 2. The saved Speed on server speech

    func testNormalSpeedPlaysServerSpeechUnchangedOnBothPaths() {
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 1.0, outputDeviceUID: ""),
                       .defaultOutput(arguments: ["/x.wav"]))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 1.0, outputDeviceUID: "speaker-1"),
                       .selectedDevice(rate: nil))
    }

    func testASavedSpeedIsAppliedToServerSpeechOnBothPaths() {
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 1.5, outputDeviceUID: ""),
                       .defaultOutput(arguments: ["-r", "1.50", "-q", "1", "/x.wav"]))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 0.75, outputDeviceUID: ""),
                       .defaultOutput(arguments: ["-r", "0.75", "-q", "1", "/x.wav"]))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 1.5, outputDeviceUID: "speaker-1"),
                       .selectedDevice(rate: 1.5))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 0.5, outputDeviceUID: "speaker-1"),
                       .selectedDevice(rate: 0.5))
    }

    func testSpeedStaysInTheSettingsRange() {
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 9, outputDeviceUID: "d"), .selectedDevice(rate: 2.0))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: 0.01, outputDeviceUID: "d"), .selectedDevice(rate: 0.5))
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: .nan, outputDeviceUID: "d"), .selectedDevice(rate: nil))
    }

    func testSuccessAndFallbackBothCarryTheSavedSpeed() throws {
        let slow = request(.kokoro, speed: 1.5, device: "speaker-1")
        let ok = ServerReadAloud.run(snapshot: slow, synthesize: { _ in .done(Self.wav()) }, backupInstalled: { _ in true })
        guard case .play(_, let played) = ok else { return XCTFail("expected server speech") }
        XCTAssertEqual(ServerReadAloud.playbackPlan(path: "/x.wav", speed: played.speed, outputDeviceUID: played.outputDeviceUID),
                       .selectedDevice(rate: 1.5))
        // Control: the fallback hands this Mac the same speed to synthesize with.
        let down = ServerReadAloud.run(snapshot: slow, synthesize: { _ in .useThisMac(fallback: nil) },
                                   backupInstalled: { _ in true })
        guard case .readLocally(let local) = down else { return XCTFail("expected a fallback") }
        XCTAssertEqual(local.speed, 1.5)
        XCTAssertEqual(local.outputDeviceUID, "speaker-1")
    }

    // MARK: 3. The fallback keeps the request's engine, voice and speed

    /// Stands in for live Settings, changed while the remote request waits.
    private final class LiveSettings {
        var engine: TTSEngine = .kokoro
        var voice = ResolvedReadAloudVoice(stored: "River", synthesis: "af_river")
        var speed = 1.5
        var snapshot: ReadAloudSnapshot { ReadAloudSnapshot(engine: engine, voice: voice, speed: speed, outputDeviceUID: "") }
    }

    func testSettingsChangedWhileTheServerWaitsDoNotChangeTheFallback() {
        let live = LiveSettings()
        let started = live.snapshot
        let action = ServerReadAloud.run(
            snapshot: started,
            synthesize: { _ in
                // The user switches engine, voice and speed while the server is working, then it fails.
                live.engine = .piper
                live.voice = ResolvedReadAloudVoice(stored: "en_US-ljspeech-high", synthesis: "en_US-ljspeech-high")
                live.speed = 0.5
                return .useThisMac(fallback: nil)
            },
            backupInstalled: { _ in true })
        guard case .readLocally(let local) = action else { return XCTFail("expected a local fallback, got \(action)") }
        XCTAssertEqual(local.engine, .kokoro)
        XCTAssertEqual(local.voice, ResolvedReadAloudVoice(stored: "River", synthesis: "af_river"))
        XCTAssertEqual(local.speed, 1.5)
        XCTAssertEqual(live.engine, .piper, "the change itself was real")
    }

    func testTheBackupCheckAlsoUsesTheRequestsEngine() {
        let live = LiveSettings()
        var checked: [TTSEngine] = []
        _ = ServerReadAloud.run(
            snapshot: live.snapshot,
            synthesize: { _ in live.engine = .piper; return .useThisMac(fallback: nil) },
            backupInstalled: { checked.append($0.engine); return true })
        XCTAssertEqual(checked, [.kokoro])
    }

    func testUnchangedSettingsFallBackWithTheSameRequest() {
        let live = LiveSettings()
        let started = live.snapshot
        let action = ServerReadAloud.run(snapshot: started, synthesize: { _ in .useThisMac(fallback: nil) },
                                     backupInstalled: { _ in true })
        XCTAssertEqual(action, .readLocally(started))
    }
}

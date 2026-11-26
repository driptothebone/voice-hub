import XCTest
@testable import VoiceCore

/// The app side of server routing (issue #52): how server answers become the results
/// the dictation queue and the local API already handle. macOS only (the
/// helpers sit next to `Services`).
final class ServerRoutingTests: XCTestCase {
    private var server: FakeSpeechServer?
    private var scratch: [URL] = []

    override func tearDown() {
        server?.stop()
        server = nil
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        super.tearDown()
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gx-routing-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(folder)
        return folder
    }

    private func router(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer,
                        log: ServerFallbackLog) throws -> SpeechServerRouter {
        let fake = try FakeSpeechServer(handler: handler)
        server = fake
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
        return SpeechServerRouter(
            isSelected: { true },
            makeClient: { SpeechServerClient(endpoint: endpoint, key: "vhk_test0001_fakeSecretForTestsOnly",
                                         limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05)) },
            log: log, budget: ServerRoutingBudget(sttBase: 2, sttPerAudioSecond: 0, ttsBase: 2, ttsPerCharacter: 0))
    }

    func testBlankServerTextIsNoSpeechLikeTheLocalPath() {
        XCTAssertEqual(ServerRouting.transcriptionResult(ServerTranscript(text: "", jobID: "a", elapsedMs: nil)), .noSpeech)
        XCTAssertEqual(ServerRouting.transcriptionResult(ServerTranscript(text: " \n", jobID: "a", elapsedMs: nil)), .noSpeech)
        XCTAssertEqual(ServerRouting.transcriptionResult(ServerTranscript(text: "Hello.", jobID: "a", elapsedMs: nil)),
                       .transcript("Hello."))
        XCTAssertEqual(Services.desktopTranscriptionDisposition(
            for: ServerRouting.transcriptionResult(ServerTranscript(text: " Hi ", jobID: "a", elapsedMs: nil))), .deliver("Hi"))
    }

    func testAPIModelsStayStrictAndOnlyDownloadableOnesPassToTheServer() {
        let none: (String) -> STTModel? = { _ in nil }
        XCTAssertNil(ServerRouting.apiWhisperModel("medium", routesToServer: false, installed: none),
                     "on this Mac a missing model is still 400")
        XCTAssertEqual(ServerRouting.apiWhisperModel("medium", routesToServer: true, installed: none)?.rawValue, "medium")
        XCTAssertEqual(ServerRouting.apiWhisperModel(" large-v3 ", routesToServer: true, installed: none)?.rawValue, "large-v3")
        XCTAssertNil(ServerRouting.apiWhisperModel("whisper-1", routesToServer: true, installed: none),
                     "a model Voice Hub does not know is never sent on")
        XCTAssertNil(ServerRouting.apiWhisperModel("../evil", routesToServer: true, installed: none))
        let installed: (String) -> STTModel? = { $0 == "small" ? STTModel(rawValue: "small") : nil }
        XCTAssertEqual(ServerRouting.apiWhisperModel("small", routesToServer: false, installed: installed)?.rawValue, "small")
    }

    func testDictationOnTheServerReturnsItsTranscriptAndKeepsTheRecording() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let gx = try router({ request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-1", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-1", "state": "done", "text": "made on the server"])
        }, log: log)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        let result = ServerRouting.transcribe(audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "auto",
                                          source: .dictation, canceller: TranscriptionCanceller(), router: gx)
        XCTAssertEqual(result, .transcript("made on the server"))
        XCTAssertEqual(server?.requests.first?.query["language"], "auto")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(log.snapshot().doneOnServer, 1)
    }

    private func deadRouter(log: ServerFallbackLog) throws -> SpeechServerRouter {
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        return SpeechServerRouter(
            isSelected: { true },
            makeClient: {
                SpeechServerClient(endpoint: endpoint, key: "vhk_test0001_fakeSecretForTestsOnly",
                               limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05))
            },
            log: log, budget: ServerRoutingBudget(sttBase: 2, sttPerAudioSecond: 0, ttsBase: 2, ttsPerCharacter: 0))
    }

    func testHealthyServerTranscribesWithNoModelInstalledHere() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let gx = try router({ request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-4", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-4", "state": "done", "text": "no model here"])
        }, log: log)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        var ranLocally = false
        let outcome = ServerRouting.transcribeReporting(
            audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "auto", source: .dictation,
            router: gx, installed: { _ in false }, local: { _, _, _, _, _ in ranLocally = true; return .failed(exitStatus: nil) })
        XCTAssertEqual(outcome, ServerRouting.Transcription(result: .transcript("no model here"), backupMissing: false,
                                                            server: TestServer.reference))
        XCTAssertFalse(ranLocally)
    }

    func testFailedServerWithNoModelHereReportsTheMissingBackupAndKeepsTheRecording() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        var ranLocally = false
        let outcome = ServerRouting.transcribeReporting(
            audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "auto", source: .dictation,
            router: try deadRouter(log: log), installed: { _ in false },
            local: { _, _, _, _, _ in ranLocally = true; return .failed(exitStatus: nil) })
        XCTAssertEqual(outcome, ServerRouting.Transcription(result: .failed(exitStatus: nil), backupMissing: true))
        XCTAssertFalse(ranLocally, "no model here, so there is nothing to run")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "the saved recording is not deleted")
        XCTAssertEqual(log.snapshot().recent.last?.localAvailable, false)
    }

    func testFailedServerWithAModelHereTranscribesOnThisMac() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        let outcome = ServerRouting.transcribeReporting(
            audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "auto", source: .dictation,
            router: try deadRouter(log: log), installed: { _ in true },
            local: { _, _, _, _, _ in .transcript("done here") })
        XCTAssertEqual(outcome, ServerRouting.Transcription(result: .transcript("done here"), backupMissing: false))
    }

    func testServerNotSelectedWithNoModelIsNotReportedAsAMissingBackup() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let off = SpeechServerRouter(isSelected: { false }, makeClient: { throw SpeechServerError.notConfigured }, log: log)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        let outcome = ServerRouting.transcribeReporting(
            audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "auto", source: .dictation,
            router: off, installed: { _ in false }, local: { _, _, _, _, _ in .failed(exitStatus: nil) })
        XCTAssertEqual(outcome, ServerRouting.Transcription(result: .failed(exitStatus: nil), backupMissing: false),
                       "this Mac alone behaves as before")
    }

    func testADiscardedDictationIsCancelledNotDoneLocally() throws {
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let gx = try router({ request in
            request.method == "POST"
                ? FakeSpeechServer.json(202, ["id": "job-2", "state": "queued"])
                : FakeSpeechServer.json(200, ["id": "job-2", "state": "running"])
        }, log: log)
        let audio = try folder().appendingPathComponent("clip.wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: audio)
        let canceller = TranscriptionCanceller()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { canceller.cancel() }
        let result = ServerRouting.transcribe(audioFile: audio.path, model: STTModel(rawValue: "large-v3"), language: "en",
                                          source: .dictation, canceller: canceller, router: gx)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(log.snapshot().fallbacks, 0)
    }

    func testServerSpeechComesBackAsWav() throws {
        // A complete WAV: since #57 the client refuses a header-only body.
        let wav = ServerAudioFixtures.pcmWAV
        let log = ServerFallbackLog(url: try folder().appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        let gx = try router({ request in
            switch (request.method, request.path) {
            case ("POST", "/tts"): return FakeSpeechServer.json(202, ["id": "job-3", "state": "queued"])
            case ("GET", "/jobs/job-3"): return FakeSpeechServer.json(200, ["id": "job-3", "state": "done"])
            default: return .reply(status: 200, contentType: "audio/wav", body: wav)
            }
        }, log: log)
        guard case .done(let audio) = ServerRouting.synthesizeWav(text: "Hello", engine: .kokoro, voice: "River",
                                                              source: .readAloud, localAvailable: false, router: gx) else {
            return XCTFail("expected server speech")
        }
        XCTAssertEqual(audio, wav)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(server?.requests.first).body)
                                 as? [String: Any])
        XCTAssertEqual(body["engine"] as? String, "kokoro")
        XCTAssertEqual(body["voice"] as? String, "River")
        XCTAssertEqual(body["format"] as? String, "wav", "other API formats are encoded on this Mac")
    }
}

import XCTest
@testable import VoiceCore

/// The dictation worker's server call (issues #52, #53, #55): only a saved
/// recording is sent, and every transcript says where it was made.
final class ServerDictationRoutingTests: XCTestCase {
    private var scratch: [URL] = []

    override func tearDown() {
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        super.tearDown()
    }

    private func recordings() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gx-dictation-\(UUID().uuidString)/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch.append(folder.deletingLastPathComponent())
        return folder
    }

    private func saved(in folder: URL, _ bytes: String = "RIFF-fake-wav-bytes") throws -> String {
        let file = folder.appendingPathComponent("\(UUID().uuidString).wav")
        try Data(bytes.utf8).write(to: file)
        return file.path
    }

    private func log(_ folder: URL) -> ServerFallbackLog {
        ServerFallbackLog(url: folder.deletingLastPathComponent().appendingPathComponent(ServerFallbackLog.fileName),
                      notify: false)
    }

    private func route(_ path: String, folder: URL, gx: FakeDictationServer, selected: Bool = true,
                       log: ServerFallbackLog, installed: Bool = true,
                       ranHere: inout Bool) -> ServerRouting.DictationOutcome {
        let router = SpeechServerRouter(isSelected: { selected }, makeClient: { gx }, log: log)
        var local = false
        let outcome = ServerRouting.transcribeDictation(
            audioFile: path, recordingsDir: folder.path, model: STTModel(rawValue: "large-v3"), language: "auto",
            router: router, installed: { _ in installed },
            local: { _, _, _, _, _ in local = true; return .transcript("made here") })
        ranHere = local
        return outcome
    }

    func testATranscriptFromTheServerIsMarkedServer() throws {
        let folder = try recordings()
        let path = try saved(in: folder)
        let gx = FakeDictationServer(answer: .success("made on the server"))
        let log = log(folder)
        var ranHere = false
        let outcome = route(path, folder: folder, gx: gx, log: log, installed: false, ranHere: &ranHere)
        XCTAssertEqual(outcome.transcription, ServerRouting.Transcription(result: .transcript("made on the server"),
                                                                      backupMissing: false, server: TestServer.reference))
        XCTAssertEqual(outcome.origin, .server)
        XCTAssertEqual(outcome.originServer, "Test server", "which server, by its name in the list (issue #80)")
        XCTAssertFalse(ranHere)
        XCTAssertEqual(gx.uploads, [URL(fileURLWithPath: path).standardizedFileURL.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the saved recording stays")
        XCTAssertEqual(log.snapshot().doneOnServer, 1)
    }

    func testAFallbackIsMarkedThisMacAndCounted() throws {
        let folder = try recordings()
        let path = try saved(in: folder)
        let log = log(folder)
        var ranHere = false
        let outcome = route(path, folder: folder, gx: FakeDictationServer(answer: .failure(.unreachable)), log: log,
                            ranHere: &ranHere)
        XCTAssertEqual(outcome.transcription.result, .transcript("made here"))
        XCTAssertEqual(outcome.origin, .thisMac)
        XCTAssertTrue(ranHere)
        XCTAssertEqual(log.snapshot().fallbacks, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testThisMacChosenIsMarkedThisMac() throws {
        let folder = try recordings()
        let path = try saved(in: folder)
        let gx = FakeDictationServer(answer: .success("never"))
        let log = log(folder)
        var ranHere = false
        let outcome = route(path, folder: folder, gx: gx, selected: false, log: log, ranHere: &ranHere)
        XCTAssertEqual(outcome.origin, .thisMac)
        XCTAssertTrue(ranHere)
        XCTAssertTrue(gx.uploads.isEmpty)
        XCTAssertEqual(log.snapshot().routed, 0, "nothing was meant for a server")
    }

    func testOnlyASavedRecordingIsEverSent() throws {
        let folder = try recordings()
        let outside = try saved(in: folder.deletingLastPathComponent())
        let empty = try saved(in: folder, "")
        let missing = folder.appendingPathComponent("not-yet.wav").path
        for path in [outside, empty, missing] {
            let gx = FakeDictationServer(answer: .success("never"))
            let log = log(folder)
            var ranHere = false
            let outcome = route(path, folder: folder, gx: gx, log: log, ranHere: &ranHere)
            XCTAssertTrue(gx.uploads.isEmpty, "\(path) is not a saved recording")
            XCTAssertTrue(ranHere, "this Mac handles it as before")
            XCTAssertEqual(outcome.origin, .thisMac)
            XCTAssertEqual(log.snapshot().fallbacks, 0, "not a server failure, so not counted as backup use")
        }
    }
}

/// A server that answers every transcription the same way and records uploads.
private final class FakeDictationServer: SpeechServerService {
    private let answer: Result<String, SpeechServerError>
    private(set) var uploads: [String] = []

    init(answer: Result<String, SpeechServerError>) { self.answer = answer }

    func health() throws -> ServerHealth {
        ServerHealth(status: "ok", version: nil, whisper: true, kokoro: true, piper: false)
    }

    func voices(engine: String?) throws -> ServerVoiceList { ServerVoiceList(engine: nil, defaultVoice: nil, voices: []) }

    func transcribe(audioFile: URL, model: String?, language: String?,
                    budget: TimeInterval, isCancelled: (() -> Bool)?) throws -> ServerTranscript {
        uploads.append(audioFile.standardizedFileURL.path)
        return ServerTranscript(text: try answer.get(), jobID: "job-1", elapsedMs: nil)
    }

    func synthesize(_ request: ServerSpeechRequest, budget: TimeInterval,
                    isCancelled: (() -> Bool)?) throws -> ServerSynthesizedAudio {
        throw SpeechServerError.unreachable
    }

    func job(id: String) throws -> ServerJob { throw SpeechServerError.unreachable }

    func checkTranscriptionAccess() throws {}
}

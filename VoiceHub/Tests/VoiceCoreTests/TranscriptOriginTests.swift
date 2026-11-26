import Foundation
import XCTest
@testable import VoiceCore

/// Speech servers (#53): where a transcript was made, and which recording may be
/// sent to a speech server (only one already saved on this Mac).
final class TranscriptOriginTests: XCTestCase {
    // MARK: - TranscriptOrigin

    func testWireValuesAreStable() {
        XCTAssertEqual(TranscriptOrigin.server.rawValue, "server")
        XCTAssertEqual(TranscriptOrigin.thisMac.rawValue, "this_mac")
        XCTAssertEqual(TranscriptOrigin.unknown.rawValue, "unknown")
        XCTAssertEqual(TranscriptOrigin.thisMac.rawValue, SpeechEngineLocation.thisMac.rawValue,
                       "the same words as the engine choice")
    }

    func testOriginRoundTripsAndANewerValueReadsAsUnknown() throws {
        for origin in TranscriptOrigin.allCases {
            let data = try JSONEncoder().encode([origin])
            XCTAssertEqual(try JSONDecoder().decode([TranscriptOrigin].self, from: data), [origin])
        }
        let newer = Data(#"["server","cloud-9","this_mac"]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([TranscriptOrigin].self, from: newer), [.server, .unknown, .thisMac],
                       "a value from a newer version never breaks the list")
    }

    // MARK: - SavedRecording

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("recordings"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var recordings: String { folder.appendingPathComponent("recordings").path }

    @discardableResult
    private func file(_ path: String, bytes: Int) -> String {
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 1, count: bytes))
        return path
    }

    func testASavedRecordingInTheRecordingsFolderIsUploadable() {
        let path = file("\(recordings)/\(UUID().uuidString).wav", bytes: 64)
        XCTAssertEqual(SavedRecording.uploadable(path: path, recordingsDir: recordings)?.path,
                       URL(fileURLWithPath: path).standardizedFileURL.path)
        XCTAssertNotNil(SavedRecording.uploadable(path: path, recordingsDir: recordings + "/"),
                        "a trailing slash on the folder does not matter")
    }

    func testNothingIsSentWithoutANonEmptySavedFile() {
        let missing = "\(recordings)/\(UUID().uuidString).wav"
        XCTAssertNil(SavedRecording.uploadable(path: missing, recordingsDir: recordings), "not saved yet")
        let empty = file("\(recordings)/empty.wav", bytes: 0)
        XCTAssertNil(SavedRecording.uploadable(path: empty, recordingsDir: recordings), "nothing recorded")
        try? FileManager.default.createDirectory(atPath: "\(recordings)/folder.wav", withIntermediateDirectories: true)
        XCTAssertNil(SavedRecording.uploadable(path: "\(recordings)/folder.wav", recordingsDir: recordings))
    }

    func testOnlyFilesDirectlyInTheRecordingsFolderAreSent() throws {
        let outside = file(folder.appendingPathComponent("elsewhere.wav").path, bytes: 64)
        XCTAssertNil(SavedRecording.uploadable(path: outside, recordingsDir: recordings))
        XCTAssertNil(SavedRecording.uploadable(path: "\(recordings)/../elsewhere.wav", recordingsDir: recordings),
                     "a path that climbs out of the folder")
        try FileManager.default.createDirectory(atPath: "\(recordings)/nested", withIntermediateDirectories: true)
        let nested = file("\(recordings)/nested/clip.wav", bytes: 64)
        XCTAssertNil(SavedRecording.uploadable(path: nested, recordingsDir: recordings))
    }

    func testASymlinkIsNeverSent() throws {
        let target = file(folder.appendingPathComponent("secret.txt").path, bytes: 64)
        let link = "\(recordings)/link.wav"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertNil(SavedRecording.uploadable(path: link, recordingsDir: recordings))
    }
}

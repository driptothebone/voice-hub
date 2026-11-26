import Foundation
import XCTest
@testable import VoiceCore

final class DiagnosticsPrivacyTests: XCTestCase {
    func testTargetDiagnosticLinesNeverContainPathsURLsOrDocumentIdentifiers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("diagnostics/log")
        let documents = ["/private/Documents/private-note.txt", "file:///private/private-note.txt",
                         "https://example.com/private-document?token=secret", "opaque-document-123"]
        for document in documents {
            let message = Diagnostics.dictationTarget(appName: "Editor", pid: 123,
                bundleID: "com.example.editor", windowCaptured: true,
                fingerprint: TargetFingerprint(windowTitle: document, document: document))
            Diagnostics.log(message, to: log.path)
        }
        let lines = try String(contentsOf: log)
        for document in documents { XCTAssertFalse(lines.contains(document)) }
        for marker in ["/private/", "file://", "https://", "doc="] { XCTAssertFalse(lines.contains(marker)) }
        XCTAssertEqual(lines.components(separatedBy: "document-present").count - 1, documents.count)
        XCTAssertTrue(Diagnostics.dictationTarget(appName: "Editor", pid: 123,
            bundleID: "com.example.editor", windowCaptured: false, fingerprint: .empty)
            .hasSuffix("no-window document-absent"))
    }

    func testTargetCaptureNeverInterpolatesDocumentIdentifiers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/VoiceCore/VoiceAppState.swift"))
        let capture = try XCTUnwrap(source.components(separatedBy: "private func captureDictationTarget() {").last)
            .components(separatedBy: "/// Surface the DECIDED target").first!
        XCTAssertFalse(capture.contains("pendingTargetFingerprint.document"))
        XCTAssertFalse(capture.contains("doc="))
    }
}

import Foundation
import XCTest
@testable import VoiceCore

/// `models.remove` deletes only inside the writable models folder: a symlink is
/// unlinked, never followed; partial downloads go too; nothing outside the
/// folder is ever touched.
final class ModelAssetRemovalTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("vh-remove-\(UUID().uuidString.prefix(8))")
        root = base.appendingPathComponent("Models")
        outside = base.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("whisper"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base {
            // Restore permissions a test may have removed, then clean up.
            for path in FileManager.default.subpaths(atPath: base.path) ?? [] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                       ofItemAtPath: base.appendingPathComponent(path).path)
            }
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func write(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private var model: URL { root.appendingPathComponent("whisper/ggml-large-v3-turbo.bin") }

    func testRemovesTheFileAndItsPartialDownloadsOnly() throws {
        try write(model, "0123456789")
        let partialA = root.appendingPathComponent("whisper/ggml-large-v3-turbo.bin.a1b2c3.part")
        let partialB = root.appendingPathComponent("whisper/ggml-large-v3-turbo.bin.zz.part")
        let unrelated = root.appendingPathComponent("whisper/ggml-large-v3.bin.q1.part")
        let sibling = root.appendingPathComponent("whisper/ggml-large-v3.bin")
        try write(partialA, "abc")
        try write(partialB, "de")
        try write(unrelated, "keep")
        try write(sibling, "keep")

        XCTAssertEqual(ModelFileRemoval.partials(of: model.path), [partialA.path, partialB.path])
        XCTAssertEqual(try ModelFileRemoval.remove(model.path, root: root.path), 15)
        for gone in [model, partialA, partialB] { XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path)) }
        for kept in [unrelated, sibling] { XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path)) }
    }

    func testLeftoverPartialsAloneAreCleanedAndNothingIsNotFound() throws {
        let partial = root.appendingPathComponent("whisper/ggml-large-v3-turbo.bin.x.part")
        try write(partial, "abcd")
        XCTAssertTrue(ModelFileRemoval.present(model.path))
        XCTAssertEqual(try ModelFileRemoval.remove(model.path, root: root.path), 4)
        XCTAssertFalse(ModelFileRemoval.present(model.path))
        XCTAssertThrowsError(try ModelFileRemoval.remove(model.path, root: root.path)) { error in
            XCTAssertEqual(error as? ModelRemovalError, .notFound)
        }
    }

    func testASymlinkIsUnlinkedAndItsTargetIsKept() throws {
        let target = outside.appendingPathComponent("real-model.bin")
        try write(target, "precious")
        try FileManager.default.createSymbolicLink(at: model, withDestinationURL: target)
        XCTAssertEqual(try ModelFileRemoval.remove(model.path, root: root.path), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "precious")
    }

    func testAFolderThatLinksOutsideTheRootIsRefused() throws {
        let linkedFolder = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: outside)
        let victim = outside.appendingPathComponent("ggml-large-v3.bin")
        try write(victim, "precious")
        let viaLink = linkedFolder.appendingPathComponent("ggml-large-v3.bin")
        XCTAssertEqual(ModelFileRemoval.problem(removing: viaLink.path, root: root.path), .outsideRoot)
        XCTAssertThrowsError(try ModelFileRemoval.remove(viaLink.path, root: root.path)) { error in
            XCTAssertEqual(error as? ModelRemovalError, .outsideRoot)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    func testPathsOutsideTheRootAreRefused() throws {
        let victim = outside.appendingPathComponent("ggml-large-v3.bin")
        try write(victim, "precious")
        XCTAssertEqual(ModelFileRemoval.problem(removing: victim.path, root: root.path), .outsideRoot)
        let traversal = root.appendingPathComponent("whisper").path + "/../../elsewhere/ggml-large-v3.bin"
        XCTAssertEqual(ModelFileRemoval.problem(removing: traversal, root: root.path), .outsideRoot)
        XCTAssertThrowsError(try ModelFileRemoval.remove(traversal, root: root.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    func testARootThatIsItselfASymlinkStillWorks() throws {
        // Source setups often link the models folder to a shared store.
        let link = base.appendingPathComponent("ModelsLink")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        try write(model, "abc")
        XCTAssertNil(ModelFileRemoval.problem(removing: link.appendingPathComponent("whisper/ggml-large-v3-turbo.bin").path,
                                              root: link.path))
        XCTAssertEqual(try ModelFileRemoval.remove(model.path, root: link.path), 3)
    }

    func testReadOnlyFoldersAndDirectoriesAreRefused() throws {
        try write(model, "abc")
        let folder = model.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertEqual(ModelFileRemoval.problem(removing: model.path, root: root.path), .readOnly)
        XCTAssertThrowsError(try ModelFileRemoval.remove(model.path, root: root.path)) { error in
            XCTAssertEqual(error as? ModelRemovalError, .readOnly)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))

        try FileManager.default.removeItem(at: model)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ModelFileRemoval.remove(model.path, root: root.path)) { error in
            XCTAssertEqual(error as? ModelRemovalError, .notAFile)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))
    }

    func testAMissingRootIsNotFound() {
        XCTAssertEqual(ModelFileRemoval.problem(removing: "/nonexistent-vh-root/whisper/x.bin",
                                                root: "/nonexistent-vh-root"), .notFound)
    }
}

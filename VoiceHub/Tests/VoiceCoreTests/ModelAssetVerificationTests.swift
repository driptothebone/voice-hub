#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// Swift SHA-256 verification, verification records and the `models.list`
/// shape. Small or sparse fixture files only.
final class ModelAssetVerificationTests: XCTestCase {
    private func temporaryDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vh-\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixtureAsset(_ payload: Data, id: String = "whisper-fixture") -> ModelAsset {
        ModelAsset(id: id, modelID: "fixture", installPath: "whisper/ggml-fixture.bin", url: "https://example.invalid/x",
                   bytes: Int64(payload.count),
                   sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
                   optional: true, isDefault: false)
    }

    private func setModificationDate(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - Verifier

    func testVerifierAcceptsTheExactFileAndNamesEachFailure() throws {
        let root = try temporaryDirectory("verify")
        let payload = Data("verified model bytes".utf8)
        let file = root.appendingPathComponent("model.bin")
        try payload.write(to: file)
        let asset = fixtureAsset(payload)

        guard case .success(let stamp) = ModelVerifier.verify(asset, at: file.path) else {
            return XCTFail("the exact file must verify")
        }
        XCTAssertEqual(stamp.bytes, Int64(payload.count))

        try Data(repeating: 0x78, count: payload.count).write(to: file)
        XCTAssertEqual(ModelVerifier.verify(asset, at: file.path), .failure(.hashMismatch))
        try Data("short".utf8).write(to: file)
        XCTAssertEqual(ModelVerifier.verify(asset, at: file.path),
                       .failure(.wrongSize(expected: Int64(payload.count), actual: 5)))
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(ModelVerifier.verify(asset, at: file.path), .failure(.missing))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertEqual(ModelVerifier.verify(asset, at: file.path), .failure(.missing))
    }

    func testFailureMessagesSayWhatIsWrongAndHowToFixIt() {
        XCTAssertEqual(ModelVerifyFailure.hashMismatch.message(title: "Whisper large-v3"),
                       "Whisper large-v3 failed verification: SHA-256 mismatch.")
        XCTAssertTrue(ModelVerifyFailure.wrongSize(expected: 10, actual: 4).message(title: "X").contains("size mismatch"))
        XCTAssertEqual(ModelVerifyFailure.missing.message(title: "X"), "X is missing.")
        XCTAssertTrue(ModelVerifyFailure.hashMismatch.localized(title: "X").contains("Repair"))
    }

    func testStreamingHashReportsProgressAboutEvery64MiBAndMatchesCryptoKit() throws {
        let root = try temporaryDirectory("hash")
        let file = root.appendingPathComponent("sparse.bin")
        let bytes: Int64 = 129 << 20
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()

        var reports: [(Int64, Int64)] = []
        let digest = try ModelVerifier.sha256(path: file.path) { reports.append(($0, $1)) }
        XCTAssertEqual(reports.map(\.0), [64 << 20, 128 << 20, bytes])
        XCTAssertTrue(reports.allSatisfy { $0.1 == bytes })

        var hasher = SHA256()
        let block = Data(count: 1 << 20)
        for _ in 0..<129 { hasher.update(data: block) }
        XCTAssertEqual(digest, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// The app hashes 1.6–3.1 GB models on a background queue. Memory must stay
    /// flat instead of keeping every 1 MiB read alive until the end.
    func testHashingALargeFileOnABackgroundQueueKeepsMemoryFlat() throws {
        let root = try temporaryDirectory("memory")
        let file = root.appendingPathComponent("sparse.bin")
        let bytes: Int64 = 1536 << 20
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()

        func peakResidentBytes() -> Int64 {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Int64(usage.ru_maxrss)   // bytes on macOS
        }
        let before = peakResidentBytes()
        let done = expectation(description: "hashed")
        var digest: String?
        DispatchQueue.global(qos: .utility).async {
            digest = try? ModelVerifier.sha256(path: file.path)
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        XCTAssertNotNil(digest)
        let growth = peakResidentBytes() - before
        XCTAssertLessThan(growth, 512 << 20, "hashing a 1.5 GiB file raised peak memory by \(growth >> 20) MiB")
    }

    func testHashingStopsWhenCancelled() throws {
        let root = try temporaryDirectory("cancel")
        let file = root.appendingPathComponent("model.bin")
        try Data("abc".utf8).write(to: file)
        XCTAssertThrowsError(try ModelVerifier.sha256(path: file.path, isCancelled: { true })) { error in
            XCTAssertEqual(error as? ModelVerifyFailure, .cancelled)
        }
        XCTAssertEqual(ModelVerifier.verify(fixtureAsset(Data("abc".utf8)), at: file.path, isCancelled: { true }),
                       .failure(.cancelled))
    }

    // MARK: - Records

    func testRecordStaysVerifiedOnlyWhileSizeAndMtimeMatch() throws {
        let root = try temporaryDirectory("record")
        let file = root.appendingPathComponent("model.bin")
        try Data("model".utf8).write(to: file)
        try setModificationDate(file, Date(timeIntervalSince1970: 1_800_000_000.25))
        let stamp = try XCTUnwrap(ModelFileStamp.of(file.path))
        let record = ModelVerificationRecord.passed(stamp, sha256: "abc", at: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(record.verifiedAt, "1970-01-01T00:00:00Z")

        XCTAssertNil(ModelVerificationRecord.status(nil, current: stamp), "never checked")
        XCTAssertEqual(ModelVerificationRecord.status(record, current: ModelFileStamp.of(file.path)), true)

        // Same size, new content: the modification time moves.
        try Data("MODEL".utf8).write(to: file)
        try setModificationDate(file, Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertEqual(ModelVerificationRecord.status(record, current: ModelFileStamp.of(file.path)), false)

        // Size change with the old modification time restored.
        try Data("model, longer".utf8).write(to: file)
        try setModificationDate(file, Date(timeIntervalSince1970: 1_800_000_000.25))
        XCTAssertEqual(ModelVerificationRecord.status(record, current: ModelFileStamp.of(file.path)), false)

        XCTAssertEqual(ModelVerificationRecord.status(record, current: nil), false, "file gone")
        XCTAssertEqual(ModelVerificationRecord.status(.failed(stamp), current: stamp), false, "check failed")
    }

    func testStoreRoundTripsRecordsAndForgetsRemovedAssets() throws {
        let root = try temporaryDirectory("store")
        let store = ModelVerificationStore(path: root.appendingPathComponent("sub/model-verification.json").path)
        XCTAssertEqual(store.load(), [:])
        let stamp = ModelFileStamp(bytes: 12, mtime: 1_800_000_000.123456)
        store.record(.passed(stamp, sha256: "aa"), for: "whisper-large-v3")
        store.record(.failed(nil), for: "whisper-large-v3-turbo")
        let loaded = store.load()
        XCTAssertEqual(loaded["whisper-large-v3"]?.sha256, "aa")
        XCTAssertEqual(loaded["whisper-large-v3"]?.bytes, 12)
        XCTAssertEqual(loaded["whisper-large-v3"]?.mtime ?? 0, 1_800_000_000.123456, accuracy: 0.000_001)
        XCTAssertEqual(loaded["whisper-large-v3-turbo"]?.ok, false)
        store.remove("whisper-large-v3")
        XCTAssertNil(store.load()["whisper-large-v3"])
        let text = try String(contentsOfFile: store.path, encoding: .utf8)
        XCTAssertTrue(text.contains("\"verified_at\""))
        XCTAssertTrue(text.contains("\"schema\" : 1"))
    }

    // MARK: - models.list

    private func inventory(root: URL, bundleRoot: String? = nil,
                           records: [String: ModelVerificationRecord] = [:],
                           task: ModelTaskStatus? = nil) -> ModelInventory {
        ModelInventory(whisperDirectory: root.appendingPathComponent("whisper").path,
                       kokoroDirectory: root.appendingPathComponent("kokoro").path,
                       writableRoot: root.path, bundleRoot: bundleRoot, records: records,
                       selectedSTT: "large-v3", ttsEngine: .kokoro,
                       enabled: ModelEnabledState(whisper: true, kokoro: true, piper: false),
                       piperInstalled: false, piperVoices: [],
                       piperDirectory: root.appendingPathComponent("piper").path, task: task)
    }

    private func model(_ json: JSONValue, _ id: String) -> JSONValue? {
        json["models"]?.arrayValue?.first { $0["id"]?.stringValue == id }
    }

    func testListReportsInstalledVerifiedSizesAndNoPaths() throws {
        let root = try temporaryDirectory("list")
        let whisper = root.appendingPathComponent("whisper")
        try FileManager.default.createDirectory(at: whisper, withIntermediateDirectories: true)
        let largeV3 = whisper.appendingPathComponent("ggml-large-v3.bin")
        FileManager.default.createFile(atPath: largeV3.path, contents: nil)
        let handle = try FileHandle(forWritingTo: largeV3)
        try handle.truncate(atOffset: UInt64(ModelCatalog.largeV3Bytes))
        try handle.close()
        try Data("partial".utf8).write(to: whisper.appendingPathComponent("ggml-large-v3-turbo.bin"))
        let kokoro = root.appendingPathComponent("kokoro")
        try FileManager.default.createDirectory(at: kokoro, withIntermediateDirectories: true)
        try Data("onnx".utf8).write(to: kokoro.appendingPathComponent("kokoro-v1.0.onnx"))
        try Data("voices".utf8).write(to: kokoro.appendingPathComponent("voices-v1.0.bin"))

        let stamp = try XCTUnwrap(ModelFileStamp.of(largeV3.path))
        let records = ["whisper-large-v3": ModelVerificationRecord.passed(
            stamp, sha256: ModelAssets.whisperLargeV3.sha256, at: Date(timeIntervalSince1970: 1_800_000_000))]
        let json = inventory(root: root, records: records).json()

        let large = try XCTUnwrap(model(json, "large-v3"))
        XCTAssertEqual(large["installed"], true)
        XCTAssertEqual(large["verified"], true)
        XCTAssertEqual(large["verified_at"], "2027-01-15T08:00:00Z")
        XCTAssertEqual(large["bytes"], .int(ModelCatalog.largeV3Bytes))
        XCTAssertEqual(large["size_on_disk"], .int(ModelCatalog.largeV3Bytes))
        XCTAssertEqual(large["selected"], true)
        XCTAssertEqual(large["default"], true)
        XCTAssertEqual(large["optional"], false)
        XCTAssertEqual(large["bundled"], false)
        XCTAssertEqual(large["downloadable"], true)
        XCTAssertEqual(large["removable"], true)
        XCTAssertEqual(large["engine"], "whisper")
        XCTAssertEqual(large["kind"], "stt")
        XCTAssertEqual(large["title"], "Whisper large-v3")

        let turbo = try XCTUnwrap(model(json, "large-v3-turbo"))
        XCTAssertEqual(turbo["installed"], false, "a truncated download is not installed")
        XCTAssertEqual(turbo["verified"], .null)
        XCTAssertEqual(turbo["size_on_disk"], 7)
        XCTAssertEqual(turbo["selected"], false)
        XCTAssertEqual(turbo["optional"], true)
        XCTAssertEqual(turbo["default"], false)

        let tts = try XCTUnwrap(model(json, "kokoro"))
        XCTAssertEqual(tts["installed"], true)
        XCTAssertEqual(tts["kind"], "tts")
        XCTAssertEqual(tts["size_on_disk"], 10)
        XCTAssertEqual(tts["selected"], true)

        let piper = try XCTUnwrap(model(json, "piper"))
        XCTAssertEqual(piper["installed"], false)
        XCTAssertEqual(piper["downloadable"], true, "Piper LJ Speech is a pinned download now")
        XCTAssertEqual(piper["removable"], false)
        XCTAssertEqual(piper["voices"], [])

        XCTAssertEqual(json["install"]?["running"], false)
        XCTAssertEqual(json["install"]?["model"], .null)
        XCTAssertEqual(json["models"]?.arrayValue?.map { $0["id"]?.stringValue ?? "" },
                       ["large-v3", "large-v3-turbo", "base", "small", "medium", "kokoro", "piper"])
        XCTAssertFalse(json.encodedString().contains(root.path), "results never contain paths")
        XCTAssertFalse(json.encodedString().contains("/whisper/"))
    }

    func testChangedKokoroFileIsNoLongerVerifiedAndAModelsFolderInsideTheAppIsReadOnly() throws {
        let root = try temporaryDirectory("bundle")
        let kokoro = root.appendingPathComponent("kokoro")
        try FileManager.default.createDirectory(at: kokoro, withIntermediateDirectories: true)
        let onnx = kokoro.appendingPathComponent("kokoro-v1.0.onnx")
        try Data("onnx".utf8).write(to: onnx)
        try Data("voices".utf8).write(to: kokoro.appendingPathComponent("voices-v1.0.bin"))
        let stamp = try XCTUnwrap(ModelFileStamp.of(onnx.path))
        let records = ["kokoro-model": ModelVerificationRecord.passed(stamp, sha256: "x"),
                       "kokoro-voices": ModelVerificationRecord.passed(
                        try XCTUnwrap(ModelFileStamp.of(kokoro.appendingPathComponent("voices-v1.0.bin").path)), sha256: "y")]
        XCTAssertEqual(model(inventory(root: root, records: records).json(), "kokoro")?["verified"], true)

        try Data("onnx changed".utf8).write(to: onnx)
        let changed = inventory(root: root, records: records).json()
        let tts = try XCTUnwrap(model(changed, "kokoro"))
        XCTAssertEqual(tts["verified"], false)
        XCTAssertEqual(tts["verified_at"], .null)
        XCTAssertEqual(tts["downloadable"], true, "a changed file can be repaired")

        // No build ships Kokoro in the app any more; a models folder somebody
        // points inside an app is read-only, so nothing is written there.
        let inside = try XCTUnwrap(model(inventory(root: root, bundleRoot: kokoro.path, records: records).json(), "kokoro"))
        XCTAssertEqual(inside["bundled"], true)
        XCTAssertEqual(inside["downloadable"], false)
        XCTAssertEqual(inside["removable"], false)
    }

    /// A packaged app (it has a VoiceHub_HOME) with an empty models folder:
    /// both default models are missing, neither is "bundled", and both offer
    /// their own verified download. This is the first-launch state of the DMG.
    func testPackagedAppWithEmptyModelsFolderOffersWhisperAndKokoroDownloads() throws {
        let root = try temporaryDirectory("firstlaunch")
        let app = try temporaryDirectory("app").appendingPathComponent("Contents/Resources/VoiceHub_HOME").path
        let json = inventory(root: root, bundleRoot: app).json()
        for id in ["large-v3", "kokoro"] {
            let entry = try XCTUnwrap(model(json, id), id)
            XCTAssertEqual(entry["installed"], false, id)
            XCTAssertEqual(entry["bundled"], false, id)
            XCTAssertEqual(entry["downloadable"], true, id)
            XCTAssertEqual(entry["default"], true, id)
            XCTAssertEqual(entry["size_on_disk"], .null, id)
            XCTAssertEqual(entry["verified"], .null, id)
        }
        XCTAssertEqual(model(json, "kokoro")?["bytes"],
                       .int(ModelAssets.kokoroModel.bytes + ModelAssets.kokoroVoices.bytes))
    }

    /// Older builds ship their Whisper models inside the app. A model that is
    /// there is bundled; one that is not (turbo) is neither bundled nor
    /// downloadable, because the app reads Whisper models only from the bundle.
    func testWhisperFolderInsideTheAppMarksOnlyPresentFilesAsBundled() throws {
        let root = try temporaryDirectory("oldembed")
        let whisper = root.appendingPathComponent("whisper")
        try FileManager.default.createDirectory(at: whisper, withIntermediateDirectories: true)
        let largeV3 = whisper.appendingPathComponent("ggml-large-v3.bin")
        FileManager.default.createFile(atPath: largeV3.path, contents: nil)
        let handle = try FileHandle(forWritingTo: largeV3)
        try handle.truncate(atOffset: UInt64(ModelCatalog.largeV3Bytes))
        try handle.close()

        let inventory = inventory(root: root, bundleRoot: whisper.path)
        XCTAssertTrue(inventory.readsFromApp(.largeV3))
        XCTAssertTrue(inventory.shipsInApp(.largeV3))
        XCTAssertTrue(inventory.readsFromApp(.largeV3Turbo))
        XCTAssertFalse(inventory.shipsInApp(.largeV3Turbo))
        XCTAssertFalse(inventory.readsFromApp(.kokoro))

        let json = inventory.json()
        let large = try XCTUnwrap(model(json, "large-v3"))
        XCTAssertEqual(large["bundled"], true)
        XCTAssertEqual(large["installed"], true)
        XCTAssertEqual(large["downloadable"], false)
        XCTAssertEqual(large["removable"], false)
        let turbo = try XCTUnwrap(model(json, "large-v3-turbo"))
        XCTAssertEqual(turbo["bundled"], false, "turbo is not in the app")
        XCTAssertEqual(turbo["installed"], false)
        XCTAssertEqual(turbo["downloadable"], false, "the app could not read a downloaded copy")
        XCTAssertEqual(turbo["removable"], false)
        XCTAssertEqual(model(json, "kokoro")?["downloadable"], true)
    }

    func testRunningTaskAndHandAddedModelsAreListed() throws {
        let root = try temporaryDirectory("task")
        let whisper = root.appendingPathComponent("whisper")
        try FileManager.default.createDirectory(at: whisper, withIntermediateDirectories: true)
        try Data("tiny".utf8).write(to: whisper.appendingPathComponent("ggml-base.en.bin"))
        let task = ModelTaskStatus(model: "large-v3-turbo", operation: .download, phase: .download,
                                   bytes: 512, total: ModelCatalog.largeV3TurboBytes)
        let json = inventory(root: root, task: task).json()
        XCTAssertEqual(json["install"]?["running"], true)
        XCTAssertEqual(json["install"]?["model"], "large-v3-turbo")
        XCTAssertEqual(json["install"]?["bytes"], 512)
        XCTAssertEqual(json["install"]?["total"], .int(ModelCatalog.largeV3TurboBytes))
        XCTAssertEqual(json["install"]?["operation"], "download")
        let extra = try XCTUnwrap(model(json, "base.en"))
        XCTAssertEqual(extra["installed"], true)
        XCTAssertEqual(extra["downloadable"], false)
        XCTAssertEqual(extra["removable"], true)
        XCTAssertEqual(extra["verified"], .null)
        XCTAssertEqual(task.progressJSON, ["model": "large-v3-turbo", "bytes": 512,
                                           "total": .int(ModelCatalog.largeV3TurboBytes), "phase": "download"])
        XCTAssertEqual(task.fraction, Double(512) / Double(ModelCatalog.largeV3TurboBytes), accuracy: 1e-12)
    }
}

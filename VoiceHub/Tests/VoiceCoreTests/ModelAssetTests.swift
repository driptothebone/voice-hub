import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// The pinned model table, the catalog's exact-size rule and strict STT model
/// selection. Uses sparse fixture files only: never a real model, never the
/// network.
final class ModelAssetTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)   // …/VoiceHub/Tests/VoiceCoreTests/ModelAssetTests.swift
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func manifestAssets() throws -> [[String: Any]] {
        let data = try Data(contentsOf: repositoryRoot.appendingPathComponent("scripts/model-manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(manifest["schema"] as? Int, 1)
        return try XCTUnwrap(manifest["assets"] as? [[String: Any]])
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vh-\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A sparse file of exactly `bytes` bytes (no disk space used on APFS).
    private func sparseFile(_ url: URL, bytes: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
    }

    // MARK: - Manifest cross-check

    func testEverySwiftAssetMatchesTheManifestExactly() throws {
        let manifest = try manifestAssets()
        for asset in ModelAssets.all {
            let entry = try XCTUnwrap(manifest.first { $0["id"] as? String == asset.id }, "\(asset.id) missing from manifest")
            XCTAssertEqual((entry["bytes"] as? NSNumber)?.int64Value, asset.bytes, asset.id)
            XCTAssertEqual(entry["sha256"] as? String, asset.sha256, asset.id)
            XCTAssertEqual(entry["url"] as? String, asset.url, asset.id)
            XCTAssertEqual(entry["install"] as? String, asset.installPath, asset.id)
            XCTAssertEqual(entry["default"] as? Bool, asset.isDefault, asset.id)
            XCTAssertEqual(entry["required"] as? Bool, !asset.optional, asset.id)
        }
    }

    func testEveryWhisperAndKokoroManifestAssetIsKnownToTheApp() throws {
        for entry in try manifestAssets() {
            let id = try XCTUnwrap(entry["id"] as? String)
            guard id.hasPrefix("whisper-") || id.hasPrefix("kokoro-") else { continue }
            XCTAssertNotNil(ModelAssets.asset(id: id), "the app does not know manifest asset \(id)")
        }
    }

    func testTurboIsPinnedToTheReviewedRevisionSizeAndHash() {
        let turbo = ModelAssets.whisperLargeV3Turbo
        XCTAssertEqual(turbo.url, "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo.bin")
        XCTAssertEqual(turbo.bytes, 1_624_555_275)
        XCTAssertEqual(turbo.sha256, "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69")
        XCTAssertEqual(turbo.installPath, "whisper/ggml-large-v3-turbo.bin")
        XCTAssertTrue(turbo.optional)
        XCTAssertFalse(turbo.isDefault)
        XCTAssertEqual(ModelCatalog.largeV3TurboBytes, turbo.bytes)
        XCTAssertEqual(ModelCatalog.largeV3Bytes, 3_095_033_483)
    }

    func testOnlyLargeV3IsTheDefaultSpeechModel() {
        let defaultWhisper = ModelAssets.all.filter { $0.isDefault && $0.installPath.hasPrefix("whisper/") }
        XCTAssertEqual(defaultWhisper.map(\.id), ["whisper-large-v3"])
        XCTAssertEqual(ManagedModel.all.filter { $0.engine == "whisper" && $0.isDefault }.map(\.id), ["large-v3"])
        XCTAssertEqual(STTModel.largeV3.rawValue, "large-v3")
        XCTAssertEqual(ManagedModel.ids, ["large-v3", "large-v3-turbo", "base", "small", "medium", "kokoro", "piper"])
        XCTAssertEqual(ManagedModel.kokoro.assets.map(\.id), ["kokoro-model", "kokoro-voices"])
        XCTAssertEqual(ManagedModel.kokoro.expectedBytes, 325_532_387 + 28_214_398)
        XCTAssertEqual(ManagedModel.piper.expectedBytes, 114_199_011 + 4_970)
        XCTAssertEqual(ManagedModel.model(" Large-V3-Turbo ")?.id, "large-v3-turbo")
        XCTAssertNil(ManagedModel.model("large"))
    }

    func testAssetPathsFollowTheEngineFolders() {
        XCTAssertEqual(ModelAssets.whisperAsset(forModel: "large-v3-turbo"), ModelAssets.whisperLargeV3Turbo)
        XCTAssertEqual(ModelAssets.whisperAsset(forModel: "large-v3"), ModelAssets.whisperLargeV3)
        XCTAssertNil(ModelAssets.whisperAsset(forModel: "base.en"))
        XCTAssertEqual(ModelAssets.path(of: ModelAssets.whisperLargeV3Turbo, whisperDirectory: "/w", kokoroDirectory: "/k"),
                       "/w/ggml-large-v3-turbo.bin")
        XCTAssertEqual(ModelAssets.path(of: ModelAssets.kokoroVoices, whisperDirectory: "/w", kokoroDirectory: "/k"),
                       "/k/voices-v1.0.bin")
    }

    /// A patch deploy replaces Resources/VoiceHubScripts only, so the
    /// installer and the manifest must travel there.
    func testBuildCopiesInstallerAndManifestIntoVoiceHubScripts() throws {
        let script = try String(contentsOf: repositoryRoot.appendingPathComponent("VoiceHub/build.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("""
          cp ../scripts/model_bootstrap.py ../scripts/model-manifest.json \\
            "$appdir/Contents/Resources/VoiceHubScripts/"
        """))
        // The embedded runtime keeps its own copies too.
        XCTAssertTrue(script.contains(#"cp ../scripts/model_bootstrap.py "$RES/scripts/model_bootstrap.py""#))
        XCTAssertTrue(script.contains(#"cp "$MODEL_MANIFEST" "$RES/ThirdParty/model-manifest.json""#))
    }

    func testResourceCopiesOfInstallerFilesAreFound() throws {
        let resources = try temporaryDirectory("res")
        let scripts = resources.appendingPathComponent("VoiceHubScripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        for name in ["model_bootstrap.py", "model-manifest.json"] {
            FileManager.default.createFile(atPath: scripts.appendingPathComponent(name).path, contents: Data())
            XCTAssertEqual(Paths.resourceScript(name, resourcesURL: resources), scripts.appendingPathComponent(name).path)
        }
        XCTAssertEqual(Paths.firstExisting([nil, "/nonexistent/x", scripts.appendingPathComponent("model-manifest.json").path]),
                       scripts.appendingPathComponent("model-manifest.json").path)
        XCTAssertNil(Paths.firstExisting([nil, "/nonexistent/x"]))
        XCTAssertTrue(Paths.modelVerificationFile.hasSuffix("/model-verification.json"))
    }

    // MARK: - Catalog exact size

    func testCatalogRequiresTheExactPinnedSizeForTurbo() throws {
        let root = try temporaryDirectory("turbo")
        let model = root.appendingPathComponent("ggml-large-v3-turbo.bin")
        for bytes in [ModelCatalog.largeV3TurboBytes - 1, ModelCatalog.largeV3TurboBytes + 1, 1] {
            try sparseFile(model, bytes: bytes)
            XCTAssertNil(ModelCatalog.resolveWhisperModel("large-v3-turbo", directory: root.path), "accepted \(bytes) bytes")
        }
        try sparseFile(model, bytes: ModelCatalog.largeV3TurboBytes)
        XCTAssertEqual(ModelCatalog.resolveWhisperModel("large-v3-turbo", directory: root.path)?.rawValue, "large-v3-turbo")
        // A turbo-sized file is not a large-v3.
        try FileManager.default.copyItem(at: model, to: root.appendingPathComponent("ggml-large-v3.bin"))
        XCTAssertNil(ModelCatalog.resolveWhisperModel("large-v3", directory: root.path))
    }

    func testInstalledModelsListPinnedOnesFirstAndSkipHelpers() throws {
        let root = try temporaryDirectory("catalog")
        try sparseFile(root.appendingPathComponent("ggml-large-v3-turbo.bin"), bytes: ModelCatalog.largeV3TurboBytes)
        try sparseFile(root.appendingPathComponent("ggml-large-v3.bin"), bytes: ModelCatalog.largeV3Bytes)
        try sparseFile(root.appendingPathComponent("ggml-base.en.bin"), bytes: 10)
        try sparseFile(root.appendingPathComponent("ggml-silero-vad.bin"), bytes: 10)
        try sparseFile(root.appendingPathComponent("ggml-large.bin"), bytes: 10)
        XCTAssertEqual(ModelCatalog.availableWhisperModels(directory: root.path).map(\.rawValue),
                       ["large-v3", "large-v3-turbo", "base.en"])
    }

    // MARK: - Strict selection

    func testLargeV3IsAlwaysSelectableEvenBeforeItIsDownloaded() throws {
        XCTAssertEqual(try STTModelSelection.resolve("large-v3", installed: []).rawValue, "large-v3")
        XCTAssertEqual(try STTModelSelection.resolve(" Large-V3 ", installed: []).rawValue, "large-v3")
        XCTAssertEqual(STTModelSelection.selectable(installed: ["large-v3-turbo", "large-v3"]), ["large-v3", "large-v3-turbo"])
    }

    func testTurboIsSelectableOnlyOnceInstalled() throws {
        XCTAssertThrowsError(try STTModelSelection.resolve("large-v3-turbo", installed: [])) { error in
            let control = error as? ControlError
            XCTAssertEqual(control?.code, .unavailable)
            XCTAssertEqual(control?.hint, "voice-hub models download large-v3-turbo")
            XCTAssertEqual(control?.details?["allowed"], ["large-v3"])
        }
        XCTAssertEqual(try STTModelSelection.resolve("large-v3-turbo", installed: ["large-v3-turbo"]).rawValue,
                       "large-v3-turbo")
    }

    func testUnknownModelsAreRefusedNeverSubstituted() {
        for raw in ["tiny", "", "large", "whisper-1"] {
            XCTAssertThrowsError(try STTModelSelection.resolve(raw, installed: ["large-v3-turbo"]), raw) { error in
                let control = error as? ControlError
                XCTAssertEqual(control?.code, .invalidArgument)
                XCTAssertEqual(control?.details?["allowed"], ["large-v3", "large-v3-turbo"])
            }
        }
        XCTAssertEqual(try STTModelSelection.resolve("base.en", installed: ["base.en"]).rawValue, "base.en")
    }

    /// Whisper is usable only when its saved switch is on and a model is
    /// installed; installing a model never turns a switched-off Whisper on.
    func testWhisperIsUsableOnlyWhenSwitchedOnAndAModelIsInstalled() {
        XCTAssertTrue(WhisperAvailability.usable(switchOn: true, hasModel: true))
        XCTAssertFalse(WhisperAvailability.usable(switchOn: true, hasModel: false))
        XCTAssertFalse(WhisperAvailability.usable(switchOn: false, hasModel: true))
        XCTAssertFalse(WhisperAvailability.usable(switchOn: false, hasModel: false))
    }
}

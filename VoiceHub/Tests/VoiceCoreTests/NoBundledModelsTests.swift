import Foundation
import XCTest
@testable import VoiceCore

/// 1.6.37: no model ships inside the app. Kokoro is a download like Whisper
/// large-v3, found only in the models folder, and a missing Kokoro is a clear
/// "not installed" answer everywhere. Temporary folders only.
final class NoBundledModelsTests: XCTestCase {
    /// VoiceHub/, from this file's compile-time path.
    private let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func temporaryDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vh-\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - Where models are read

    func testModelsAreReadOnlyFromTheModelsFolder() throws {
        XCTAssertEqual(Paths.whisperModelsDir, "\(Paths.modelsRoot)/whisper")
        XCTAssertEqual(Paths.kokoroModelsDir, "\(Paths.modelsRoot)/kokoro")
        XCTAssertEqual(Paths.kokoroVoicesArchive, "\(Paths.modelsRoot)/kokoro/voices-v1.0.bin")
        XCTAssertEqual(ModelAssets.path(of: ModelAssets.kokoroModel), "\(Paths.modelsRoot)/kokoro/kokoro-v1.0.onnx")

        // No lookup of a model folder inside the app, now or by a later edit.
        let paths = try String(contentsOf: packageRoot.appendingPathComponent("Sources/VoiceCore/EngineModels.swift"),
                               encoding: .utf8)
        XCTAssertFalse(paths.contains("bundled(\"models\""), "Paths must not look for models inside the app")
        let synth = try String(contentsOf: packageRoot.appendingPathComponent("kokoro-synth.sh"), encoding: .utf8)
        XCTAssertFalse(synth.contains("$VOICEHUB_HOME/models"), "the packaged helper reads Kokoro from the models folder")
    }

    func testHelpersAreToldTheAppsModelsFolder() {
        XCTAssertEqual(Services.subprocessEnv["VOICEHUB_MODELS_ROOT"], Paths.modelsRoot)
    }

    // MARK: - Kokoro present or missing

    func testKokoroIsAvailableOnlyWithBothDownloadedFiles() throws {
        let models = try temporaryDirectory("kokoro")
        let check = { ModelCatalog.kokoroAvailable(modelDirectory: models.path, environment: [:],
                                                   python: "/bin/sh", synthesizer: "/bin/sh") }
        XCTAssertFalse(check(), "an empty models folder has no Kokoro")

        try Data("onnx".utf8).write(to: models.appendingPathComponent("kokoro-v1.0.onnx"))
        XCTAssertFalse(check(), "the voices file is part of the model")
        try Data().write(to: models.appendingPathComponent("voices-v1.0.bin"))
        XCTAssertFalse(check(), "an empty file is not a model")
        try Data("voices".utf8).write(to: models.appendingPathComponent("voices-v1.0.bin"))
        XCTAssertTrue(check())

        XCTAssertFalse(ModelCatalog.kokoroAvailable(modelDirectory: models.path, environment: [:],
                                                    python: "/nonexistent/python3", synthesizer: "/bin/sh"),
                       "the runtime must be there too")
    }

    func testMissingKokoroIsReportedAsNotInstalledBeforeOff() throws {
        let missing = try XCTUnwrap(KokoroServerReadiness.refusal(installed: false, enabled: true))
        XCTAssertEqual(missing["error"] as? String, "kokoro not installed")
        XCTAssertEqual(missing["reason"] as? String, "not_installed")
        XCTAssertEqual(missing["hint"] as? String, KokoroServerReadiness.notInstalledHint)
        XCTAssertTrue(KokoroServerReadiness.notInstalledHint.contains("voice-hub models download kokoro"))
        XCTAssertEqual(KokoroServerReadiness.refusal(installed: false, enabled: false)?["error"] as? String,
                       "kokoro not installed", "downloading is the first step, so it is named first")
        XCTAssertEqual(KokoroServerReadiness.refusal(installed: true, enabled: false)?["error"] as? String,
                       "kokoro disabled")
        XCTAssertNil(KokoroServerReadiness.refusal(installed: true, enabled: true))
        // The answer is plain JSON (the server's .json response encodes it).
        XCTAssertTrue(JSONSerialization.isValidJSONObject(missing))
    }

    func testMissingKokoroShowsTheOneOrangeNotice() {
        XCTAssertTrue(SpeechModelWarning.isNeeded(whisperInstalled: true, kokoroAvailable: false))
    }

    // MARK: - Downloads

    func testKokoroIsADefaultVerifiedDownloadLikeLargeV3() throws {
        let kokoro = try XCTUnwrap(ManagedModel.model("kokoro"))
        XCTAssertEqual(kokoro.assets.map(\.id), ["kokoro-model", "kokoro-voices"])
        XCTAssertTrue(kokoro.isDefault)
        XCTAssertFalse(kokoro.optional)
        XCTAssertEqual(kokoro.expectedBytes, 353_746_785, "Settings says Download 354 MB")
        for asset in kokoro.assets {
            XCTAssertTrue(asset.url.hasPrefix("https://"), asset.id)
            XCTAssertEqual(asset.sha256.count, 64, asset.id)
            XCTAssertTrue(asset.installPath.hasPrefix("kokoro/"), asset.id)
        }
        XCTAssertEqual(ManagedModel.all.filter(\.isDefault).map(\.id), ["large-v3", "kokoro"])
    }
}

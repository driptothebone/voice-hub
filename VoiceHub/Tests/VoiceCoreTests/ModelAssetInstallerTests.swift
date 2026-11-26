import Foundation
import XCTest
@testable import VoiceCore

/// The generalized installer, driven by a fake "python" shell script that
/// prints what model_bootstrap.py prints. No Python, no network, no models.
final class ModelAssetInstallerTests: XCTestCase {
    private let queue = DispatchQueue(label: "model-installer-tests")

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vh-installer-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Writes an executable script; `$ARGS` in `body` is the arguments file.
    private func fakePython(_ body: String, in directory: URL) throws -> (python: String, arguments: URL) {
        let arguments = directory.appendingPathComponent("arguments.txt")
        let script = directory.appendingPathComponent("python3")
        let text = "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(arguments.path)'\n"
            + body.replacingOccurrences(of: "$ARGS", with: arguments.path)
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script.path, arguments)
    }

    private func run(_ python: String, assets: [String], verifyOnly: Bool = false,
                     handle: ModelTaskHandle = ModelTaskHandle(),
                     onStart: (ModelTaskHandle) -> Void = { _ in })
        -> (progress: [ModelInstallProgress], result: Result<[String: ModelInstallOutcome], ModelInstallerFailure>?) {
        var progress: [ModelInstallProgress] = []
        var result: Result<[String: ModelInstallOutcome], ModelInstallerFailure>?
        let done = expectation(description: "installer finished")
        let started = ModelInstaller.install(
            assetIDs: assets, verifyOnly: verifyOnly, python: python,
            script: "/fixture/model_bootstrap.py", manifest: "/fixture/model-manifest.json",
            modelsRoot: "/fixture/models", environment: ["PATH": "/usr/bin:/bin"],
            handle: handle, callbackQueue: queue,
            progress: { progress.append($0) },
            completion: { result = $0; done.fulfill() })
        onStart(started)
        wait(for: [done], timeout: 15)
        return queue.sync { (progress, result) }
    }

    func testInstallPassesTheAssetAndReportsProgressAndOutcome() throws {
        let directory = try temporaryDirectory()
        let fake = try fakePython("""
        echo "whisper-large-v3-turbo: 1024 bytes SHA-256 abc -> somewhere"
        echo "Selected --asset whisper-large-v3-turbo: 1024 bytes (0.00 GB)."
        echo "progress whisper-large-v3-turbo 512 1024"
        echo "progress whisper-large-v3-turbo 1024 1024"
        echo "activated verified whisper-large-v3-turbo"
        echo "Selected model setup complete."
        exit 0
        """, in: directory)
        let outcome = run(fake.python, assets: ["whisper-large-v3-turbo"])
        XCTAssertEqual(outcome.progress.map(\.copiedBytes), [512, 1024])
        XCTAssertEqual(outcome.progress.last?.assetID, "whisper-large-v3-turbo")
        XCTAssertEqual(try outcome.result?.get(), ["whisper-large-v3-turbo": .downloaded])
        let arguments = try String(contentsOf: fake.arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(arguments, ["-I", "-B", "/fixture/model_bootstrap.py",
                                   "--manifest", "/fixture/model-manifest.json",
                                   "--models-root", "/fixture/models",
                                   "--asset", "whisper-large-v3-turbo"])
    }

    func testVerifyOnlyAndSeveralAssets() throws {
        let directory = try temporaryDirectory()
        let fake = try fakePython("""
        echo "verified existing kokoro-model"
        echo "verified existing kokoro-voices"
        exit 0
        """, in: directory)
        let outcome = run(fake.python, assets: ["kokoro-model", "kokoro-voices"], verifyOnly: true)
        XCTAssertEqual(try outcome.result?.get(), ["kokoro-model": .verifiedExisting, "kokoro-voices": .verifiedExisting])
        let arguments = try String(contentsOf: fake.arguments, encoding: .utf8)
        XCTAssertTrue(arguments.hasSuffix("--asset\nkokoro-model\n--asset\nkokoro-voices\n--verify-only\n"))
    }

    func testFailureCarriesTheInstallersReasonNotItsWholeTranscript() throws {
        let directory = try temporaryDirectory()
        let fake = try fakePython("""
        echo "progress whisper-large-v3-turbo 512 1024"
        echo "Traceback (most recent call last):" >&2
        echo "  File \\"model_bootstrap.py\\", line 1, in <module>" >&2
        echo "RuntimeError: SHA-256 mismatch for whisper-large-v3-turbo" >&2
        exit 1
        """, in: directory)
        let outcome = run(fake.python, assets: ["whisper-large-v3-turbo"])
        guard case .failure(let failure)? = outcome.result else { return XCTFail("expected a failure") }
        guard case .process(1, _) = failure else { return XCTFail("expected the exit status, got \(failure)") }
        XCTAssertEqual(failure.localizedDescription, "RuntimeError: SHA-256 mismatch for whisper-large-v3-turbo")
        XCTAssertEqual(ModelInstallerFailure.summary(of: "progress a 1 2\n\n"), "")
        XCTAssertEqual(ModelInstallerFailure.process(3, "").localizedDescription, "Model installer failed with status 3.")
    }

    func testCancelStopsTheRunAndReportsCancelled() throws {
        let directory = try temporaryDirectory()
        let fake = try fakePython("exec /bin/sleep 30\n", in: directory)
        let started = Date()
        let outcome = run(fake.python, assets: ["whisper-large-v3"]) { handle in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { handle.cancel() }
        }
        guard case .failure(.cancelled)? = outcome.result else { return XCTFail("expected cancelled") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testCancelBeforeStartNeverLaunches() throws {
        let directory = try temporaryDirectory()
        let fake = try fakePython("exit 0\n", in: directory)
        let handle = ModelTaskHandle()
        handle.cancel()
        let outcome = run(fake.python, assets: ["whisper-large-v3"], handle: handle)
        guard case .failure(.cancelled)? = outcome.result else { return XCTFail("expected cancelled") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.arguments.path), "the script must not run")
    }

    func testMissingPythonFailsToLaunch() {
        let outcome = run("/nonexistent/python3", assets: ["whisper-large-v3"])
        guard case .failure(.launch)? = outcome.result else { return XCTFail("expected a launch failure") }
    }

    func testProgressParserAndOutcomeLinesAreExact() {
        XCTAssertEqual(ModelInstallProgress.parse("progress whisper-large-v3-turbo 1 4")?.fraction, 0.25)
        XCTAssertNil(ModelInstallProgress.parse("progress whisper-large-v3-turbo 5 4"))
        XCTAssertNil(ModelInstallProgress.parse("progress whisper-large-v3-turbo 1 4 extra"))
        XCTAssertEqual(ModelInstallOutcome.parse(transcript: """
            whisper-large-v3: 3 bytes SHA-256 x -> y
            verified existing whisper-large-v3
            activated verified whisper-large-v3-turbo
            Selected model setup complete.
            """), ["whisper-large-v3": .verifiedExisting, "whisper-large-v3-turbo": .downloaded])
    }

    func testPythonIsTheBundledOneElseSystemPython() throws {
        let directory = try temporaryDirectory()
        let bundled = try fakePython("exit 0\n", in: directory).python
        XCTAssertEqual(ModelInstaller.pythonExecutable(bundled: bundled, system: "/nonexistent"), bundled)
        XCTAssertEqual(ModelInstaller.pythonExecutable(bundled: "/nonexistent/python3", system: bundled), bundled)
        XCTAssertEqual(ModelInstaller.pythonExecutable(bundled: nil, system: bundled), bundled)
        XCTAssertNil(ModelInstaller.pythonExecutable(bundled: nil, system: "/nonexistent"))
    }
}

import Foundation

struct ModelInstallProgress: Equatable {
    let assetID: String
    let copiedBytes: Int64
    let expectedBytes: Int64

    var fraction: Double {
        Double(copiedBytes) / Double(expectedBytes)
    }

    static func parse(_ line: String) -> ModelInstallProgress? {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count == 4,
              fields[0] == "progress",
              let copied = Int64(fields[2]),
              let expected = Int64(fields[3]),
              expected > 0,
              copied >= 0,
              copied <= expected else { return nil }
        return ModelInstallProgress(
            assetID: String(fields[1]),
            copiedBytes: copied,
            expectedBytes: expected
        )
    }
}

/// What the installer did with one asset, from its "activated verified <id>" /
/// "verified existing <id>" lines.
enum ModelInstallOutcome: String, Equatable {
    case downloaded
    case verifiedExisting = "verified_existing"

    static func parse(transcript: String) -> [String: ModelInstallOutcome] {
        var outcomes: [String: ModelInstallOutcome] = [:]
        for line in transcript.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 3 else { continue }
            switch (fields[0], fields[1]) {
            case ("activated", "verified"): outcomes[String(fields[2])] = .downloaded
            case ("verified", "existing"): outcomes[String(fields[2])] = .verifiedExisting
            default: continue
            }
        }
        return outcomes
    }
}

enum ModelInstallerFailure: LocalizedError, Equatable {
    case launch(String)
    case process(Int32, String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .launch(let message):
            return message
        case .process(let status, let output):
            let detail = Self.summary(of: output)
            return detail.isEmpty
                ? "Model installer failed with status \(status)."
                : detail
        case .cancelled:
            return "Model installation was cancelled."
        }
    }

    /// The installer's last meaningful line (Python prints the reason last, e.g.
    /// "RuntimeError: SHA-256 mismatch for whisper-large-v3"), never the whole
    /// transcript or a progress line.
    static func summary(of output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && ModelInstallProgress.parse($0) == nil }
        return lines.last ?? ""
    }
}

/// A running installer or check. `cancel()` is safe from any thread, before or
/// after the process starts; the bootstrap script removes its partial download
/// on SIGTERM, so a cancelled install never leaves a half-written model behind.
final class ModelTaskHandle {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if running?.isRunning == true { running?.terminate() }
    }

    /// Records the process; returns false (and stops it) when already cancelled.
    fileprivate func attach(_ process: Process) -> Bool {
        lock.lock()
        self.process = process
        let stop = cancelled
        lock.unlock()
        if stop, process.isRunning { process.terminate() }
        return !stop
    }
}

enum ModelInstaller {
    /// Python for the bootstrap script: the app's own runtime when bundled, else
    /// the system Python 3 that source builds rely on.
    static func pythonExecutable(bundled: String? = Paths.bundledPython,
                                 system: String = Paths.systemPython) -> String? {
        let fm = FileManager.default
        if let bundled, fm.isExecutableFile(atPath: bundled) { return bundled }
        return fm.isExecutableFile(atPath: system) ? system : nil
    }

    static func arguments(script: String, manifest: String, modelsRoot: String,
                          assetIDs: [String], verifyOnly: Bool) -> [String] {
        var arguments = ["-I", "-B", script, "--manifest", manifest, "--models-root", modelsRoot]
        for id in assetIDs { arguments += ["--asset", id] }
        if verifyOnly { arguments.append("--verify-only") }
        return arguments
    }

    /// Runs `model_bootstrap.py --asset <id>…` (or `--verify-only`). Progress and
    /// completion arrive on `callbackQueue`; the completion carries each asset's
    /// outcome. Returns `handle`, which can cancel the run.
    @discardableResult
    static func install(
        assetIDs: [String],
        verifyOnly: Bool = false,
        python: String,
        script: String,
        manifest: String,
        modelsRoot: String,
        environment: [String: String]? = nil,
        handle: ModelTaskHandle = ModelTaskHandle(),
        callbackQueue: DispatchQueue = .main,
        progress: @escaping (ModelInstallProgress) -> Void,
        completion: @escaping (Result<[String: ModelInstallOutcome], ModelInstallerFailure>) -> Void
    ) -> ModelTaskHandle {
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = arguments(script: script, manifest: manifest, modelsRoot: modelsRoot,
                                          assetIDs: assetIDs, verifyOnly: verifyOnly)
            process.standardOutput = output
            process.standardError = output
            var env = environment ?? Services.subprocessEnv
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = env

            guard !handle.isCancelled else {
                callbackQueue.async { completion(.failure(.cancelled)) }
                return
            }
            do {
                #if os(Linux)
                try ProcessLaunch.run(process)
                #else
                try process.run()
                #endif
            } catch {
                callbackQueue.async { completion(.failure(.launch(error.localizedDescription))) }
                return
            }
            _ = handle.attach(process)

            var pending = ""
            var transcript = ""
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                let chunk = String(decoding: data, as: UTF8.self)
                transcript.append(chunk)
                if transcript.count > 24_000 {
                    transcript.removeFirst(transcript.count - 24_000)
                }
                pending.append(chunk)
                let lines = pending.split(separator: "\n", omittingEmptySubsequences: false)
                pending = String(lines.last ?? "")
                for line in lines.dropLast() {
                    if let parsed = ModelInstallProgress.parse(String(line)) {
                        callbackQueue.async { progress(parsed) }
                    }
                }
            }
            process.waitUntilExit()
            if let parsed = ModelInstallProgress.parse(pending) {
                callbackQueue.async { progress(parsed) }
            }

            let status = process.terminationStatus
            let cancelled = handle.isCancelled
            callbackQueue.async {
                if cancelled {
                    completion(.failure(.cancelled))
                } else if status == 0 {
                    completion(.success(ModelInstallOutcome.parse(transcript: transcript)))
                } else {
                    completion(.failure(.process(status, transcript)))
                }
            }
        }
        return handle
    }
}

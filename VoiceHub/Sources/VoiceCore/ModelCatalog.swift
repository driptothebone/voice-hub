import Foundation

/// Discovers which voice models/engines are actually installed by scanning the
/// configurable model store. This makes the app model-agnostic:
/// whatever the user has on disk shows up in the pickers; what they don't have
/// doesn't.
enum ModelCatalog {
    static func resolveWhisperModel(
        _ name: String,
        directory: String = Paths.whisperModelsDir
    ) -> STTModel? {
        let safe = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard !safe.isEmpty, safe.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        let path = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("ggml-\(safe).bin").path
        // Cheap preflight only; full SHA-256 verification runs off the main
        // thread (ModelVerifier or the installer). Follow model-store symlinks but
        // reject directories, empty/truncated files, and a pinned model
        // (large-v3, large-v3-turbo) whose size is not exactly the pinned size.
        guard usableModelFile(path, expectedBytes: ModelAssets.whisperAsset(forModel: safe)?.bytes)
        else { return nil }
        return STTModel(rawValue: safe)
    }

    static let largeV3Bytes: Int64 = ModelAssets.whisperLargeV3.bytes
    static let largeV3TurboBytes: Int64 = ModelAssets.whisperLargeV3Turbo.bytes

    static func usableModelFile(_ path: String, expectedBytes: Int64? = nil) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let bytes = values.fileSize, bytes > 0
        else { return false }
        return expectedBytes.map { Int64(bytes) == $0 } ?? true
    }

    /// Availability is a prerequisite check, not proof that inference will succeed.
    static func callableEngines(
        enabled: ModelEnabledState,
        whisperDirectory: String = Paths.whisperModelsDir,
        whisperExecutable: String = Paths.whisperCli,
        kokoro: Bool = kokoroAvailable(),
        piper: Bool = piperAvailable()
    ) -> [String: Bool] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: whisperDirectory)) ?? []
        let whisper = entries.contains { entry in
            guard entry.hasPrefix("ggml-"), entry.hasSuffix(".bin") else { return false }
            let name = String(entry.dropFirst(5).dropLast(4))
            guard !name.contains("silero"), !name.contains("vad"),
                  !name.contains("was-"), name != "large" else { return false }
            return resolveWhisperModel(name, directory: whisperDirectory) != nil
        } && FileManager.default.isExecutableFile(atPath: whisperExecutable)
        return ["whisper": enabled.whisper && whisper,
                "kokoro": enabled.kokoro && kokoro,
                "piper": enabled.piper && piper]
    }

    /// Whisper models present as `ggml-<name>.bin`, excluding helper/alias files.
    /// Pinned models come first in manifest order (large-v3, then turbo), then
    /// any others by name.
    static func availableWhisperModels(directory: String = Paths.whisperModelsDir) -> [STTModel] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return []
        }
        var seen = Set<String>()
        var models: [STTModel] = []
        for entry in entries.sorted() {
            guard entry.hasPrefix("ggml-"), entry.hasSuffix(".bin") else { continue }
            let raw = String(entry.dropFirst("ggml-".count).dropLast(".bin".count))
            // Skip VAD helper, the bare "large" alias, and stale renamed dumps.
            if raw.contains("silero") || raw.contains("vad") || raw.contains("was-") || raw == "large" {
                continue
            }
            if resolveWhisperModel(raw, directory: directory) != nil, seen.insert(raw).inserted {
                models.append(STTModel(rawValue: raw))
            }
        }
        let pinned = ModelAssets.all.map(\.modelID)
        return models.sorted { a, b in
            let ia = pinned.firstIndex(of: a.rawValue) ?? Int.max
            let ib = pinned.firstIndex(of: b.rawValue) ?? Int.max
            return ia != ib ? ia < ib : a.rawValue < b.rawValue
        }
    }

    /// Kokoro is usable when its two downloaded files are in the models folder
    /// (never inside the app) and the runtime that speaks them is present.
    static func kokoroAvailable(
        modelDirectory: String = Paths.kokoroModelsDir,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        python: String = Paths.bundledPython ?? "\(Paths.kokoroDir)/venv/bin/python3",
        synthesizer: String = Paths.voicehubSynth
    ) -> Bool {
        let model = environment["VOICEHUB_KOKORO_MODEL"] ?? "\(modelDirectory)/\(ModelAssets.kokoroModel.fileName)"
        let voices = environment["VOICEHUB_KOKORO_VOICES"] ?? "\(modelDirectory)/\(ModelAssets.kokoroVoices.fileName)"
        return usableModelFile(model) && usableModelFile(voices)
            && FileManager.default.isExecutableFile(atPath: python)
            && FileManager.default.isExecutableFile(atPath: synthesizer)
    }


    static func piperAvailable() -> Bool {
        // Need voices, plus a working Python to run `-m piper` (bundled, or the
        // dev venv's). Mirrors Services.synthesizePiperWav.
        guard !Services.availablePiperVoices().isEmpty else { return false }
        return Services.piperPython() != nil
    }

    /// TTS engines with model files present. Never empty, so the picker always
    /// has at least one entry (defaults to Kokoro).
    static func availableTTSEngines() -> [TTSEngine] {
        [.kokoro, .piper]
    }

    static func whisperAvailable() -> Bool {
        !availableWhisperModels().isEmpty
    }

}

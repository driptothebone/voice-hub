#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // swift-crypto: the same API on Linux
#endif
import Foundation

/// One pinned, hash-verified download. Mirrors an entry of
/// `scripts/model-manifest.json`; `ModelAssetTests` cross-checks every field, so
/// the app and the installer can never disagree about a size or a hash.
struct ModelAsset: Equatable {
    /// Manifest id, e.g. "whisper-large-v3" (what `model_bootstrap.py --asset` takes).
    let id: String
    /// The model this file belongs to, as the CLI names it ("large-v3", "kokoro").
    let modelID: String
    /// Path relative to the models root, e.g. "whisper/ggml-large-v3.bin".
    let installPath: String
    let url: String
    let bytes: Int64
    let sha256: String
    /// Manifest `"required": false`: offered, never installed unless asked for.
    let optional: Bool
    /// Manifest `"default"`: installed by `--stt` / `--all`.
    let isDefault: Bool

    var fileName: String { (installPath as NSString).lastPathComponent }
}

enum ModelAssets {
    static let whisperLargeV3 = ModelAsset(
        id: "whisper-large-v3", modelID: "large-v3",
        installPath: "whisper/ggml-large-v3.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3.bin",
        bytes: 3_095_033_483,
        sha256: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2",
        optional: false, isDefault: true)

    static let whisperLargeV3Turbo = ModelAsset(
        id: "whisper-large-v3-turbo", modelID: "large-v3-turbo",
        installPath: "whisper/ggml-large-v3-turbo.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo.bin",
        bytes: 1_624_555_275,
        sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
        optional: true, isDefault: false)

    static let kokoroModel = ModelAsset(
        id: "kokoro-model", modelID: "kokoro",
        installPath: "kokoro/kokoro-v1.0.onnx",
        url: "https://huggingface.co/ExNihilus/kokoro-onnx/resolve/9f31909e46def1b473b178c9fd330e00801fa1f4/kokoro-v1.0.onnx",
        bytes: 325_532_387,
        sha256: "7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5",
        optional: false, isDefault: true)

    static let kokoroVoices = ModelAsset(
        id: "kokoro-voices", modelID: "kokoro",
        installPath: "kokoro/voices-v1.0.bin",
        url: "https://huggingface.co/ExNihilus/kokoro-onnx/resolve/9f31909e46def1b473b178c9fd330e00801fa1f4/voices-v1.0.bin",
        bytes: 28_214_398,
        sha256: "bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d",
        optional: false, isDefault: true)

    static let whisperBase = ModelAsset(
        id: "whisper-base", modelID: "base",
        installPath: "whisper/ggml-base.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.bin",
        bytes: 147_951_465,
        sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
        optional: true, isDefault: false)

    static let whisperSmall = ModelAsset(
        id: "whisper-small", modelID: "small",
        installPath: "whisper/ggml-small.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small.bin",
        bytes: 487_601_967,
        sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
        optional: true, isDefault: false)

    static let whisperMedium = ModelAsset(
        id: "whisper-medium", modelID: "medium",
        installPath: "whisper/ggml-medium.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-medium.bin",
        bytes: 1_533_763_059,
        sha256: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208",
        optional: true, isDefault: false)

    static let piperModel = ModelAsset(
        id: "piper-ljspeech-model", modelID: "piper",
        installPath: "piper/voices/en_US-ljspeech-high.onnx",
        url: "https://huggingface.co/rhasspy/piper-voices/resolve/c10ece1aade47bb51c153c893d14e5bf8e5b7117/en/en_US/ljspeech/high/en_US-ljspeech-high.onnx",
        bytes: 114_199_011,
        sha256: "5d4f08ba6a2a48c44592eed3ce56bf85e9de3dd4e20df90541ae68a8310c029a",
        optional: true, isDefault: false)

    static let piperConfig = ModelAsset(
        id: "piper-ljspeech-config", modelID: "piper",
        installPath: "piper/voices/en_US-ljspeech-high.onnx.json",
        url: "https://huggingface.co/rhasspy/piper-voices/resolve/c10ece1aade47bb51c153c893d14e5bf8e5b7117/en/en_US/ljspeech/high/en_US-ljspeech-high.onnx.json",
        bytes: 4_970,
        sha256: "7e1f4634af596d83cca997fb7a931ba80b70f8a316a2655ee69c55365e0ace14",
        optional: true, isDefault: false)

    static let all: [ModelAsset] = [whisperLargeV3, whisperLargeV3Turbo, whisperBase, whisperSmall, whisperMedium, kokoroModel, kokoroVoices, piperModel, piperConfig]

    static func asset(id: String) -> ModelAsset? { all.first { $0.id == id } }

    /// The pinned Whisper file for a ggml model name ("large-v3" → ggml-large-v3.bin).
    static func whisperAsset(forModel name: String) -> ModelAsset? {
        all.first { $0.installPath == "whisper/ggml-\(name).bin" }
    }

    /// Where the app reads an asset: Whisper files from the Whisper models
    /// folder, Kokoro files from the Kokoro folder. Both sit in the models
    /// folder; no model ships inside the app.
    static func path(of asset: ModelAsset,
                     whisperDirectory: String = Paths.whisperModelsDir,
                     kokoroDirectory: String = Paths.kokoroModelsDir,
                     piperDirectory: String = Paths.piperVoicesDir) -> String {
        let directory = asset.installPath.hasPrefix("whisper/") ? whisperDirectory
            : asset.installPath.hasPrefix("piper/") ? piperDirectory : kokoroDirectory
        return "\(directory)/\(asset.fileName)"
    }
}

/// A model as Settings and the control channel name it. Kokoro is two files;
/// Piper downloads the reviewed LJ Speech voice and its configuration.
struct ManagedModel: Equatable {
    let id: String
    let engine: String
    let kind: String
    let title: String
    let assets: [ModelAsset]
    let isDefault: Bool
    let optional: Bool

    var expectedBytes: Int64? { assets.isEmpty ? nil : assets.reduce(0) { $0 + $1.bytes } }

    static let largeV3 = ManagedModel(id: "large-v3", engine: "whisper", kind: "stt", title: "Whisper large-v3",
                                      assets: [ModelAssets.whisperLargeV3], isDefault: true, optional: false)
    static let largeV3Turbo = ManagedModel(id: "large-v3-turbo", engine: "whisper", kind: "stt",
                                           title: "Whisper large-v3-turbo",
                                           assets: [ModelAssets.whisperLargeV3Turbo], isDefault: false, optional: true)
    static let kokoro = ManagedModel(id: "kokoro", engine: "kokoro", kind: "tts", title: "Kokoro",
                                     assets: [ModelAssets.kokoroModel, ModelAssets.kokoroVoices],
                                     isDefault: true, optional: false)
    static let base = ManagedModel(id: "base", engine: "whisper", kind: "stt", title: "Whisper base",
                                     assets: [ModelAssets.whisperBase], isDefault: false, optional: true)
    static let small = ManagedModel(id: "small", engine: "whisper", kind: "stt", title: "Whisper small",
                                     assets: [ModelAssets.whisperSmall], isDefault: false, optional: true)
    static let medium = ManagedModel(id: "medium", engine: "whisper", kind: "stt", title: "Whisper medium",
                                     assets: [ModelAssets.whisperMedium], isDefault: false, optional: true)
    static let piper = ManagedModel(id: "piper", engine: "piper", kind: "tts", title: "Piper",
                                    assets: [ModelAssets.piperModel, ModelAssets.piperConfig], isDefault: false, optional: true)

    static let all: [ManagedModel] = [largeV3, largeV3Turbo, base, small, medium, kokoro, piper]
    static var ids: [String] { all.map(\.id) }

    static func model(_ id: String) -> ManagedModel? {
        let wanted = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all.first { $0.id == wanted }
    }

    /// The display title for any Whisper model name, pinned or not.
    static func whisperTitle(_ name: String) -> String {
        all.first { $0.engine == "whisper" && $0.id == name }?.title ?? "Whisper \(name)"
    }
}

// MARK: - Verification records

/// Size and modification time of a file (symlinks followed). A verification
/// record stays valid only while both are unchanged.
struct ModelFileStamp: Equatable {
    let bytes: Int64
    /// Seconds since 1970, with the file system's sub-second precision.
    let mtime: Double

    static func of(_ path: String) -> ModelFileStamp? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        #if canImport(Darwin)
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        #else
        let mtime = Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1_000_000_000
        #endif
        return ModelFileStamp(bytes: Int64(info.st_size), mtime: mtime)
    }

    func matches(_ other: ModelFileStamp) -> Bool {
        bytes == other.bytes && abs(mtime - other.mtime) < 0.000_001
    }
}

/// The outcome of the last full SHA-256 check of one asset.
struct ModelVerificationRecord: Codable, Equatable {
    var bytes: Int64
    var mtime: Double
    /// The digest that matched; nil when the check failed.
    var sha256: String?
    /// ISO-8601 UTC time of the check (passed or failed).
    var verifiedAt: String
    var ok: Bool

    enum CodingKeys: String, CodingKey {
        case bytes, mtime, sha256, ok
        case verifiedAt = "verified_at"
    }

    static func passed(_ stamp: ModelFileStamp, sha256: String, at date: Date = Date()) -> Self {
        Self(bytes: stamp.bytes, mtime: stamp.mtime, sha256: sha256,
             verifiedAt: ControlTime.string(date).stringValue ?? "", ok: true)
    }

    static func failed(_ stamp: ModelFileStamp?, at date: Date = Date()) -> Self {
        Self(bytes: stamp?.bytes ?? 0, mtime: stamp?.mtime ?? 0, sha256: nil,
             verifiedAt: ControlTime.string(date).stringValue ?? "", ok: false)
    }

    /// `true` while the file still has the size and mtime that passed; `false`
    /// when the check failed or the file changed (or vanished) since; `nil`
    /// when the asset was never fully checked.
    static func status(_ record: Self?, current: ModelFileStamp?) -> Bool? {
        guard let record else { return nil }
        guard record.ok, let current else { return false }
        return current.matches(ModelFileStamp(bytes: record.bytes, mtime: record.mtime))
    }
}

/// `<appSupport>/model-verification.json`: asset id → last check. Written on the
/// main thread after an install, repair or verify; read by `models.list`.
struct ModelVerificationStore {
    let path: String

    init(path: String = Paths.modelVerificationFile) { self.path = path }

    private struct File: Codable {
        var schema = 1
        var assets: [String: ModelVerificationRecord] = [:]
    }

    func load() -> [String: ModelVerificationRecord] {
        guard let data = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        return file.assets
    }

    func record(_ record: ModelVerificationRecord?, for assetID: String) {
        var assets = load()
        assets[assetID] = record
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(File(assets: assets)) else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func remove(_ assetID: String) { record(nil, for: assetID) }
}

// MARK: - Verification (Swift only, no Python)

enum ModelVerifyFailure: Error, Equatable {
    case missing
    case wrongSize(expected: Int64, actual: Int64)
    case hashMismatch
    case unreadable
    case cancelled

    /// Plain English for the control channel and logs.
    func message(title: String) -> String {
        switch self {
        case .missing: return "\(title) is missing."
        case .wrongSize(let expected, let actual):
            return "\(title) failed verification: size mismatch (expected \(expected) bytes, found \(actual))."
        case .hashMismatch: return "\(title) failed verification: SHA-256 mismatch."
        case .unreadable: return "\(title) could not be read."
        case .cancelled: return "Verification of \(title) was cancelled."
        }
    }

    /// For the Settings row.
    func localized(title: String) -> String {
        switch self {
        case .missing: return L("%@ is missing. Click Repair to download it again.", title)
        case .wrongSize: return L("%@ has the wrong size. Click Repair to download it again.", title)
        case .hashMismatch: return L("%@ is damaged (SHA-256 mismatch). Click Repair to download it again.", title)
        case .unreadable: return L("%@ could not be read.", title)
        case .cancelled: return L("Cancelled")
        }
    }
}

enum ModelVerifier {
    static let readBytes = 1 << 20
    static let progressStepBytes: Int64 = 64 << 20

    /// Streaming SHA-256 in 1 MiB reads. `progress(read, total)` fires about
    /// every 64 MiB and once at the end. Never call it on the main thread.
    static func sha256(path: String,
                       progress: ((Int64, Int64) -> Void)? = nil,
                       isCancelled: () -> Bool = { false }) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw ModelVerifyFailure.unreadable }
        defer { try? handle.close() }
        let total = ModelFileStamp.of(path)?.bytes ?? 0
        var hasher = SHA256()
        var read: Int64 = 0
        var nextReport = progressStepBytes
        while true {
            if isCancelled() { throw ModelVerifyFailure.cancelled }
            let chunk: Data
            // Each read hands back an autoreleased buffer; without a pool per
            // read they pile up until the whole file is hashed (measured: about
            // 1.9 GB of memory for large-v3 on a background queue).
            do { chunk = try autoreleasepool { try handle.read(upToCount: readBytes) ?? Data() } }
            catch { throw ModelVerifyFailure.unreadable }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            read += Int64(chunk.count)
            if read >= nextReport {
                progress?(read, total)
                nextReport = read + progressStepBytes
            }
        }
        progress?(read, max(total, read))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Full check of one asset at `path`: present, exact size, exact SHA-256.
    /// Returns the stamp taken before hashing, so a file changed mid-check
    /// shows as changed afterwards rather than as verified.
    static func verify(_ asset: ModelAsset, at path: String,
                       progress: ((Int64, Int64) -> Void)? = nil,
                       isCancelled: () -> Bool = { false }) -> Result<ModelFileStamp, ModelVerifyFailure> {
        guard let stamp = ModelFileStamp.of(path) else { return .failure(.missing) }
        guard stamp.bytes == asset.bytes else {
            return .failure(.wrongSize(expected: asset.bytes, actual: stamp.bytes))
        }
        do {
            let digest = try sha256(path: path, progress: progress, isCancelled: isCancelled)
            return digest == asset.sha256.lowercased() ? .success(stamp) : .failure(.hashMismatch)
        } catch let failure as ModelVerifyFailure {
            return .failure(failure)
        } catch {
            return .failure(.unreadable)
        }
    }
}

#if !canImport(ObjectiveC)
/// Linux has no Objective-C autorelease pools; run the body directly.
@inline(__always)
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result {
    try body()
}
#endif

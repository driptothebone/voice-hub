import Foundation

/// Which local speech engines are enabled. Voice Hub owns this file and watches
/// it for changes so command-line tooling can update the state safely.
struct ModelEnabledState: Codable, Equatable {
    var whisper: Bool
    var kokoro: Bool
    var piper: Bool

    init(whisper: Bool, kokoro: Bool, piper: Bool = false) {
        self.whisper = whisper
        self.kokoro = kokoro
        self.piper = piper
    }

    /// Decode defensively: a missing key keeps a sane default instead of throwing
    /// (so an older file that lacks `piper` still loads, and unknown keys are
    /// ignored).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        whisper = try c.decodeIfPresent(Bool.self, forKey: .whisper) ?? true
        kokoro = try c.decodeIfPresent(Bool.self, forKey: .kokoro) ?? true
        piper = try c.decodeIfPresent(Bool.self, forKey: .piper) ?? false
    }

    /// Whisper and Kokoro are the public defaults. Piper remains an explicit
    /// optional/future pack and is never enabled by an absent state file.
    static let defaults = ModelEnabledState(whisper: true, kokoro: true, piper: false)

    /// Read from disk, falling back to defaults if the file is missing or
    /// unparseable. A fresh source install enables Whisper/Kokoro but not Piper.
    static func load() -> ModelEnabledState {
        guard let data = FileManager.default.contents(atPath: Paths.modelsEnabledFile),
              let state = try? JSONDecoder().decode(ModelEnabledState.self, from: data)
        else { return .defaults }
        return state
    }

    /// Persist to the shared file. Voice Hub writes this whenever the user flips
    /// a model toggle in Settings; command-line integrations can watch the same
    /// stable JSON file.
    func save() {
        let url = URL(fileURLWithPath: Paths.modelsEnabledFile)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Watches `Paths.modelsEnabledFile` and invokes `onChange` (on the main
/// runloop) with the new state whenever another local tool rewrites it. Polls the
/// file's modification date + size: cheap, and robust against the atomic-write
/// inode churn that silently breaks a vnode (DispatchSource) watch.
final class ModelEnabledWatcher {
    private var timer: Timer?
    private var lastSignature: String
    private let onChange: (ModelEnabledState) -> Void

    init(onChange: @escaping (ModelEnabledState) -> Void) {
        self.onChange = onChange
        self.lastSignature = Self.signature()
    }

    func start() {
        // Seed lastSignature in init so we don't fire on the first tick; the
        // caller seeds its own state from ModelEnabledState.load() at launch.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.check()
        }
        timer?.tolerance = 0.3
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        let sig = Self.signature()
        guard sig != lastSignature else { return }
        lastSignature = sig
        onChange(ModelEnabledState.load())
    }

    private static func signature() -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: Paths.modelsEnabledFile)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? Int) ?? 0
        return "\(mtime)-\(size)"
    }
}

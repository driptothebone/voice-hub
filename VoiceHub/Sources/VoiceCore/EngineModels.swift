import Foundation
#if os(Linux)
import VoiceHubControl
#endif

enum TTSEngine: String, CaseIterable, Identifiable {
    case kokoro = "Kokoro"
    case piper = "Piper"
    var id: String { rawValue }
}

enum PlaybackState: Equatable {
    case idle, generating, playing, paused
}

/// Pure decision for the Kokoro playback poll: maps the on-disk signals
/// voicehub-speak.sh leaves behind to a PlaybackState. The mpv IPC socket only
/// exists on the dev (mpv) player; the packaged build plays via afplay, which
/// has no socket — there the state file ("playing"/"paused", written just
/// before the player launches, removed with the wav when it exits) is the
/// truth. Requiring the wav alongside the state file keeps a stale state file
/// from faking playback forever.
enum PlaybackPoll {
    static func decide(
        socketUp: Bool,
        stateRaw: String?,
        lockUp: Bool,
        wavUp: Bool,
        awaitingStart: Bool
    ) -> PlaybackState {
        let state = stateRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        if socketUp { return state == "paused" ? .paused : .playing }
        if state != nil, wavUp { return state == "paused" ? .paused : .playing }
        if lockUp || wavUp { return .generating }
        if awaitingStart { return .generating }
        return .idle
    }
}

enum STTState {
    case idle, recording, transcribing
}

/// A Whisper model, identified by its ggml suffix (e.g. "large-v3-turbo").
/// Built dynamically from whatever `ggml-*.bin` files exist in the model store,
/// so the picker reflects what the user actually has installed.
struct STTModel: Identifiable, Hashable {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }

    var id: String { rawValue }
    var filename: String { "ggml-\(rawValue).bin" }

    var displayName: String {
        rawValue
            .replacingOccurrences(of: ".", with: "-")
            .split(separator: "-")
            .map { part -> String in
                let s = String(part)
                if s.lowercased() == "en" { return "EN" }
                if s.lowercased().hasPrefix("v"), Int(s.dropFirst()) != nil { return s.uppercased() }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }

    static let largeV3 = STTModel(rawValue: "large-v3")
}

struct Voice: Identifiable, Hashable {
    let id: String
    let name: String
    let language: String
}

extension Notification.Name {
    static let dismissPopover = Notification.Name("VoiceHub.dismissPopover")
}

enum Paths {
    #if os(Linux)
    /// An absolute `$HOME` wins on Linux (ControlEndpoint.homeDirectory), so
    /// the server and the voice-hub command agree on the data folder.
    static let home = ControlEndpoint.homeDirectory { FileManager.default.homeDirectoryForCurrentUser.path }
    #else
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    #endif

    // ── Self-contained bundle support ────────────────────────────────────────
    // When Voice Hub runs as a packaged .app, build.sh embeds runtimes +
    // vendored binaries under Contents/Resources/VoiceHub_HOME. No model ships
    // in the app: every model lives in the writable models folder. We
    // derive that root from Bundle.main (no launcher/env-var needed) and pass it
    // to spawned shell scripts as VOICEHUB_HOME. Running from `swift build`
    // (no .app) leaves bundleRoot nil → every resolve() falls back to the
    // configurable per-user data directory.
    // NOTE: a signed Resources dir is READ-ONLY — read-only assets (binaries,
    // scripts) resolve into the bundle; anything the app WRITES
    // (configs, enabled-state) must live in the writable appSupportDir instead.
    static let bundleRoot: String? = {
        guard let res = Bundle.main.resourceURL else { return nil }
        let root = res.appendingPathComponent("VoiceHub_HOME").path
        return FileManager.default.fileExists(atPath: root) ? root : nil
    }()

    /// Path inside the embedded bundle home, or nil when not bundled.
    static func bundled(_ parts: String...) -> String? {
        guard let root = bundleRoot else { return nil }
        return ([root] + parts).joined(separator: "/")
    }

    /// Small scripts are copied into every app bundle, including source builds
    /// that keep models and engine binaries outside the application.
    static func resourceScript(_ name: String) -> String? {
        resourceScript(name, resourcesURL: Bundle.main.resourceURL)
    }

    static func resourceScript(_ name: String, resourcesURL: URL?) -> String? {
        guard let resources = resourcesURL?.path else { return nil }
        let path = "\(resources)/VoiceHubScripts/\(name)"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Prefer the bundled path when it exists; else the system/dev path.
    static func resolve(_ bundledPath: String?, _ system: String) -> String {
        if let b = bundledPath, FileManager.default.fileExists(atPath: b) { return b }
        return system
    }

    /// Resolve an executable from the bundle, an explicit environment override,
    /// PATH, or common Homebrew prefixes (in that order).
    static func executable(
        _ name: String,
        bundledPath: String?,
        environmentKey: String,
        fallbacks: [String]
    ) -> String {
        let fm = FileManager.default
        if let bundledPath, fm.isExecutableFile(atPath: bundledPath) { return bundledPath }
        if let override = ProcessInfo.processInfo.environment[environmentKey],
           fm.isExecutableFile(atPath: override) {
            return override
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ":") {
            let candidate = String(directory) + "/" + name
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        for candidate in fallbacks where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return fallbacks.first ?? name
    }

    /// Distribution install locations searched after PATH on Linux; none on macOS.
    static func linuxFallbacks(_ name: String) -> [String] {
        #if os(Linux)
        return ["\(home)/.local/bin/\(name)", "/usr/bin/\(name)"]
        #else
        return []
        #endif
    }

    // Kokoro TTS — the source install's runtime dir (its venv + config). The
    // packaged app uses its embedded Python instead and keeps no Kokoro folder.
    static let kokoroDir = "\(modelsRoot)/kokoro/runtime"
    // Writable: voice/speed config. In the bundle it goes to appSupportDir
    // (seeded on first launch); in dev it stays alongside the runtime (shared
    // with local command-line clients).
    static let kokoroConfig = bundleRoot != nil
        ? "\(appSupportDir)/kokoro-config.json"
        : "\(kokoroDir)/config.json"
    static let kokoroStop = resolve(resourceScript("kokoro-stop.sh"), "\(voicehubDir)/kokoro-stop.sh")
    static let playbackDirectory = NSTemporaryDirectory() + "voicehub-playback"
    static let mpvSocket = "\(playbackDirectory)/mpv.sock"
    static let ttsStateFile = "\(playbackDirectory)/state"
    static let ttsLockFile = "\(playbackDirectory)/lock"
    static let ttsWavFile = "\(playbackDirectory)/current.wav"
    // Whisper STT config (model/language) — WRITABLE. In the bundle it lives in
    // the writable appSupportDir; in dev it stays with the models.
    static let wisprConfig = bundleRoot != nil
        ? "\(appSupportDir)/whisper-config.json"
        : "\(modelsRoot)/whisper/config.json"
    // Piper TTS — onnx voices + the piper CLI. Bundled: voices ship
    // in the bundle and `piper` is installed into the shared bundled Python; dev:
    // piper-tts in its own venv under the model store.
    static let piperDir = "\(modelsRoot)/piper"
    /// Dev: the model store's piper-tts venv Python, run as `python -m piper`
    /// (never the `piper` console script, whose baked interpreter path breaks
    /// when a venv moves between machines).
    #if os(Linux)
    /// Linux: Kokoro and Piper share one runtime (linux/install-tts-runtime.sh
    /// installs both into the Kokoro venv from requirements/linux.lock).
    static let piperVenvPython = ProcessInfo.processInfo.environment["VOICEHUB_PIPER_PYTHON"]
        ?? "\(kokoroDir)/venv/bin/python3"
    #else
    static let piperVenvPython = ProcessInfo.processInfo.environment["VOICEHUB_PIPER_PYTHON"]
        ?? "\(appSupportDir)/piper-runtime/bin/python3"
    #endif
    static let piperVoicesDir = "\(piperDir)/voices"
    static let piperDefaultVoice = "en_US-ljspeech-high"
    // Source checkout used only by an unbundled development build. Public builds
    // should set VOICEHUB_SOURCE_ROOT rather than relying on a machine path.
    static let voicehubDir = ProcessInfo.processInfo.environment["VOICEHUB_SOURCE_ROOT"]
        ?? FileManager.default.currentDirectoryPath
    // TTS shell scripts are read-only → bundled under VoiceHub_HOME/scripts when
    // packaged, else read from the repo working copy in dev.
    static let voicehubSpeak = resolve(resourceScript("voicehub-speak.sh") ?? bundled("scripts", "voicehub-speak.sh"),
                                       "\(voicehubDir)/voicehub-speak.sh")
    static let helperSupervisor = resolve(resourceScript("helper_supervisor.py") ?? bundled("scripts", "helper_supervisor.py"),
                                           "\(voicehubDir)/helper_supervisor.py")
    static let voicehubSynth = resolve(resourceScript("kokoro-synth.sh") ?? bundled("scripts", "kokoro-synth.sh"),
                                       "\(voicehubDir)/kokoro-synth.sh")
    // THE canonical Kokoro voice catalog — read by the Swift resolver AND by both
    // synthesis scripts (which find it as a sibling of their own path), so there
    // is exactly one mapping table. Ships alongside the scripts.
    static let kokoroVoiceCatalog = resolve(resourceScript("kokoro-voices.json") ?? bundled("scripts", "kokoro-voices.json"),
                                            "\(voicehubDir)/kokoro-voices.json")
    // Voice Hub's own STT/TTS network server (serves Whisper + Kokoro to the
    // local machine or an explicitly enabled private network).
    static let serverPort: UInt16 = Bundle.main.bundleIdentifier?.hasSuffix(".candidate") == true ? 18788 : 8788
    #if os(Linux)
    /// Linux follows XDG: `$XDG_DATA_HOME/voicehub`, else `~/.local/share/voicehub`.
    static let appSupportDir = ProcessInfo.processInfo.environment["VOICEHUB_APP_SUPPORT_DIR"]
        ?? linuxDataDir(environment: ProcessInfo.processInfo.environment, home: home)
    #else
    static let appSupportDir = ProcessInfo.processInfo.environment["VOICEHUB_APP_SUPPORT_DIR"]
        ?? "\(home)/Library/Application Support/\(Bundle.main.bundleIdentifier?.hasSuffix(".candidate") == true ? "VoiceHubCandidate" : "VoiceHub")"
    #endif

    /// XDG data directory for Voice Hub on Linux. A relative or empty
    /// `XDG_DATA_HOME` is ignored, as the XDG spec requires.
    static func linuxDataDir(environment: [String: String], home: String) -> String {
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") { return "\(xdg)/voicehub" }
        return "\(home)/.local/share/voicehub"
    }
    static let networkServerStateFile = "\(appSupportDir)/network-server.json"
    static let diagnosticLog = ProcessInfo.processInfo.environment["VOICEHUB_DIAGNOSTIC_LOG"]
        ?? "\(appSupportDir)/Diagnostics/voicehub.log"
    static let shell = "/bin/bash"
    static let systemPython = "/usr/bin/python3"
    #if DEBUG
    /// The scenario runner points this at /usr/bin/true: `pkill` matches the
    /// user's processes, so a test must never signal real players.
    static let pkill = ProcessInfo.processInfo.environment["VOICEHUB_PKILL"] ?? "/usr/bin/pkill"
    #else
    static let pkill = "/usr/bin/pkill"
    #endif
    static let mpv = executable(
        "mpv", bundledPath: bundled("bin", "mpv"), environmentKey: "VOICEHUB_MPV",
        fallbacks: ["/opt/homebrew/bin/mpv", "/usr/local/bin/mpv"]
    )
    // The ONE models folder, for every build: Whisper and Kokoro are downloaded
    // here (Settings → Models) and read only from here, never from inside the
    // app. Override this location with VOICEHUB_MODELS_ROOT when managing
    // models externally.
    static let modelsRoot = ProcessInfo.processInfo.environment["VOICEHUB_MODELS_ROOT"]
        ?? "\(appSupportDir)/Models"
    static let bundledPython = bundled("python", "bin", "python3")
    // The model installer and its pinned manifest. Every app bundle carries a
    // copy in Resources/VoiceHubScripts (so a patch deploy, which replaces that
    // folder, delivers new manifest entries); embedded builds also keep one in
    // VoiceHub_HOME; a `swift run` uses the checkout's scripts/ folder.
    static let modelBootstrap = firstExisting(
        [resourceScript("model_bootstrap.py"), bundled("scripts", "model_bootstrap.py")]
            + sourceScripts("model_bootstrap.py"))
    static let modelManifest = firstExisting(
        [resourceScript("model-manifest.json"), bundled("ThirdParty", "model-manifest.json")]
            + sourceScripts("model-manifest.json"))
    /// Last full SHA-256 check per model asset (see ModelVerificationStore).
    static let modelVerificationFile = "\(appSupportDir)/model-verification.json"

    static func firstExisting(_ candidates: [String?]) -> String? {
        candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// `scripts/<name>` of the source checkout, for unbundled development runs only.
    static func sourceScripts(_ name: String) -> [String] {
        guard bundleRoot == nil, resourceScript(name) == nil else { return [] }
        let source = URL(fileURLWithPath: voicehubDir, isDirectory: true)
        return [source.appendingPathComponent("../scripts/\(name)").standardizedFileURL.path,
                source.appendingPathComponent("scripts/\(name)").standardizedFileURL.path]
    }
    static let whisperModelsDir = "\(modelsRoot)/whisper"
    static let kokoroModelsDir = "\(modelsRoot)/kokoro"
    // The voice archive is a numpy .npz (a zip of <voice>.npy members) — read to
    // confirm which catalogued voices are REALLY installed.
    static let kokoroVoicesArchive = "\(kokoroModelsDir)/voices-v1.0.bin"
    // Model-enabled state. Owned/written by Voice Hub (Settings → Models) and
    // watched so an external local write is still honoured. Format:
    // {"whisper": Bool, "kokoro": Bool, "piper": Bool}.
    // WRITABLE — a packaged app keeps it in appSupportDir; in dev it stays in
    // the shared model store.
    static let modelsEnabledFile = bundleRoot != nil
        ? "\(appSupportDir)/models-enabled.json"
        : "\(modelsRoot)/models-enabled.json"
    // Whisper STT. The pinned source build defaults under Application Support;
    // VOICEHUB_WHISPER_RUNTIME_ROOT supports an explicit alternate location.
    static let whisperRuntimeRoot = ProcessInfo.processInfo.environment["VOICEHUB_WHISPER_RUNTIME_ROOT"]
        ?? "\(appSupportDir)/whisper-runtime"
    static let bundledWhisper = bundled("bin", "whisper")
    // The shipped wrapper is also the path for the bundled decoder; every
    // non-bundled decoder is passed to the same source wrapper explicitly.
    static let whisperWrapper = bundledWhisper ?? resourceScript("whisper_wrapper.sh")
        ?? "\(voicehubDir)/build/whisper_wrapper.sh"
    static let whisperCli: String = {
        let native = "\(whisperRuntimeRoot)/bin/whisper-real"
        let launcher = "\(whisperRuntimeRoot)/bin/whisper-cli"
        let selected = executable(
            "whisper-cli", bundledPath: bundledWhisper, environmentKey: "VOICEHUB_WHISPER_CLI",
            fallbacks: [native, launcher, "/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
                + linuxFallbacks("whisper-cli")
        )
        // The pinned source runtime ships both this wrapper and the raw binary.
        // If PATH selected its wrapper, don't send the same audio through it twice.
        if selected == launcher && FileManager.default.isExecutableFile(atPath: native) { return native }
        return selected
    }()
    // Whisper ggml models live in the central store (config.json sits alongside
    // them now — see wisprConfig). The old ~/.config/open-wispr tree is gone.
    static let wisprModelsDir = whisperModelsDir
    static let recordingFile = Bundle.main.bundleIdentifier?.hasSuffix(".candidate") == true
        ? "/tmp/voicehub-candidate-recording.wav" : "/tmp/voicehub-recording.wav"
    // Durable per-job dictation recordings (queued STT). Lives in appSupport (NOT
    // /tmp) so an enqueued recording survives until it is delivered or explicitly
    // discarded — the decoupled capture→transcribe queue must never lose audio.
    static let dictationRecordingsDir = "\(appSupportDir)/recordings"
    // Manifest of in-flight/undelivered dictation jobs so the queue survives an
    // app restart or crash without losing recorded audio.
    static let dictationManifest = "\(appSupportDir)/dictation-jobs.json"
    // Recent dictation transcripts (last 20) for the STT "Recent" history menu.
    static let transcriptHistoryFile = "\(appSupportDir)/transcript-history.json"
    // ffmpeg suite (audio chunking for long-form STT)
    static let ffmpeg = executable(
        "ffmpeg", bundledPath: bundled("bin", "ffmpeg"), environmentKey: "VOICEHUB_FFMPEG",
        fallbacks: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] + linuxFallbacks("ffmpeg")
    )
    static let ffprobe = executable(
        "ffprobe", bundledPath: bundled("bin", "ffprobe"), environmentKey: "VOICEHUB_FFPROBE",
        fallbacks: ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"] + linuxFallbacks("ffprobe")
    )
}

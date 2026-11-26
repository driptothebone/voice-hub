#if os(Linux)
import Foundation
import VoiceHubControl

/// macOS keeps its approval checks in `DoctorPermissions`
/// (VoiceAppState+Permissions.swift). Linux has no such approvals; only the
/// namespace exists so the shared `DoctorIssues` rules compile unchanged.
enum DoctorPermissions {}

/// `doctor` on the headless server: the same report shape as the macOS app
/// (docs/CLI.md), with `permissions` empty (`{}`: Linux has no app approvals,
/// so no permission issues) and `dictation` holding only the Whisper switch
/// and readiness. Adds `platform` and a `tts_runtime` check, which macOS
/// does not need (its runtime ships inside the app).
enum HeadlessDoctor {
    static func doctor(_ call: ControlCall) {
        call.onMain { state in
            let permissions: JSONValue = .object([:])
            let models = state.modelsJSON()
            let network = state.networkStatusJSON()
            let dictation = state.doctorDictationJSON()
            var issues = DoctorIssues.compute(permissions: permissions, models: models,
                                              network: network, dictation: dictation).map(\.json)
            issues += runtimeIssues()
            let info = AppBundleInfo.infoDictionary
            let app: JSONValue = [
                "version": .optional(info?["CFBundleShortVersionString"] as? String),
                "build": .optional(info?["CFBundleVersion"] as? String),
                "bundle_id": .null,
                "running": true,
            ]
            call.reply.succeed([
                "app": app,
                "platform": "linux",
                "permissions": permissions,
                "models": models,
                "network": network,
                "dictation": dictation,
                "tts_runtime": .bool(kokoroRuntimePresent),
                "issues": .array(issues),
            ])
        }
    }

    static var kokoroRuntimePresent: Bool {
        FileManager.default.isExecutableFile(atPath: "\(Paths.kokoroDir)/venv/bin/python3")
    }

    /// What the Linux install still lacks: whisper-cli, ffmpeg, the Kokoro/Piper
    /// Python runtime. Warnings: a command fixes each one.
    static func runtimeIssues(fileManager: FileManager = .default) -> [JSONValue] {
        var issues: [JSONValue] = []
        func issue(_ id: String, _ message: String, _ action: String) {
            issues.append(DoctorIssue(id: id, severity: .warning, message: message, action: action).json)
        }
        if !fileManager.isExecutableFile(atPath: Paths.whisperCli) {
            issue("whisper_cli", "whisper-cli was not found, so speech to text can't run.",
                  "Run linux/build-whisper.sh, or set VOICEHUB_WHISPER_CLI to a whisper-cli binary")
        }
        if !fileManager.isExecutableFile(atPath: Paths.ffmpeg) {
            issue("ffmpeg", "ffmpeg was not found, so uploaded audio can't be converted.",
                  "Install ffmpeg (Debian/Ubuntu: sudo apt install ffmpeg)")
        }
        if !kokoroRuntimePresent {
            issue("tts_runtime", "The Python runtime for Kokoro and Piper is not installed, so text to speech can't run.",
                  "Run linux/install-tts-runtime.sh from the Voice Hub source tree")
        }
        return issues
    }
}
#endif

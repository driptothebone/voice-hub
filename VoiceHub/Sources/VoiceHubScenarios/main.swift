import AppKit
import Foundation
import VoiceCore

// Scenario runner for the scenario tests (Tests/VoiceCoreTests/ScenarioTests).
//   VoiceHubScenarios <scenario>   → one line of JSON on stdout
// Every path the app writes is moved to a temporary folder BEFORE anything
// reads `Paths`, and this process has its own settings domain, wiped before
// and after, so a run never touches an installed Voice Hub. Debug builds only.

let scratch = NSTemporaryDirectory() + "vh-scenario-\(getpid())"
let environment = [
    "VOICEHUB_APP_SUPPORT_DIR": scratch + "/support",
    "VOICEHUB_MODELS_ROOT": scratch + "/models",
    "VOICEHUB_DIAGNOSTIC_LOG": scratch + "/voicehub.log",
    // No helper scripts: nothing is synthesized or played.
    "VOICEHUB_SOURCE_ROOT": scratch + "/no-scripts",
    "VOICEHUB_WHISPER_CLI": "/usr/bin/true",
    // Stopping speech signals players with pkill, user-wide: never from a test
    // (it would reach the read-aloud of a Voice Hub running on this Mac).
    "VOICEHUB_PKILL": "/usr/bin/true",
    "VOICEHUB_SERVER_ENABLED": "0",
    "VOICEHUB_CONTROL_DISABLED": "1",
]
for (key, value) in environment { setenv(key, value, 1) }
unsetenv("VOICEHUB_SERVER_TOKEN")
try? FileManager.default.createDirectory(atPath: scratch + "/support", withIntermediateDirectories: true)
// The voice catalog (a JSON table, not a script) so voice names resolve.
if let catalog = ProcessInfo.processInfo.environment["VOICEHUB_SCENARIO_VOICE_CATALOG"] {
    try? FileManager.default.createDirectory(atPath: scratch + "/no-scripts", withIntermediateDirectories: true)
    try? FileManager.default.copyItem(atPath: catalog, toPath: scratch + "/no-scripts/kokoro-voices.json")
}
let domain = ProcessInfo.processInfo.processName
UserDefaults.standard.removePersistentDomain(forName: domain)
// No completion sounds from a test run.
UserDefaults.standard.set(false, forKey: "stt.chimeEnabled")

NSApplication.shared.setActivationPolicy(.prohibited)
let name = CommandLine.arguments.dropFirst().first ?? ""
#if DEBUG
print(VoiceScenarios.run(name))
#else
print(#"{"error":"scenarios need a debug build"}"#)
#endif
UserDefaults.standard.removePersistentDomain(forName: domain)
try? FileManager.default.removeItem(atPath: scratch)
exit(0)

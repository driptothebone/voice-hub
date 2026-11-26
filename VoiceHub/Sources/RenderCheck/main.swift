import AppKit
import AVFoundation
#if DEBUG
@testable import VoiceCore
#else
import VoiceCore
#endif

// Dev-only layout check. Usage:
//   swift run RenderCheck [popover|window|settings] [standard|retro] [width] [output.png] [height] [scroll]
//   swift run RenderCheck recording [standard|retro] [width] [output.png] [level 0...1 | e.g. -24dB]
//   swift run RenderCheck menubar [output-dir]   (menu-bar icon, real size + zoom)
//   swift run RenderCheck wordmark [output-dir]  (Retro title at 1x and 2x)
//   swift run RenderCheck perf [standard|retro] [rounds]  (time opening Settings)
//   swift run RenderCheck piper [out.wav] [text]  (speak through the app's Piper path)
//   (legacy: swift run RenderCheck [width])
// Fixtures (environment): VOICEHUB_RENDER_PLAYBACK=generating|playing|paused,
// VOICEHUB_RENDER_RECENT=demo (a Recent transcript history), VOICEHUB_RENDER_JOBS=demo,
// VOICEHUB_RENDER_SPEECH=server|backup|offline, VOICEHUB_RENDER_WINDOW_RECORDING=1,
// VOICEHUB_RENDER_FIXTURE_ONLY=1 (debug: skip app startup; render only, no real models or checks).
// VOICEHUB_RENDER_SERVERS=ready|partial|offline|blocked|badkey|checking|notsetup|form (Settings → Models:
// two speech servers, the first in that state; was VOICEHUB_RENDER_GX). #96 adds pair-code, pair-key,
// pair-link, pair-link-bad, pair-wrong-code, pair-unfinished, found, found-none, lan-denied and detail.

// Isolate from a running Voice Hub BEFORE anything reads `Paths`: rendering
// builds a real VoiceAppState, which otherwise shares the installed app's
// Application Support state files (network-server.json is watched as the
// server on/off switch), tries to bind :8788 and appends to /tmp/voicehub.log.
let scratchRoot = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
let scratch = URL(fileURLWithPath: scratchRoot, isDirectory: true)
    .appendingPathComponent("voicehub-rendercheck-\(getpid())").path
try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
setenv("VOICEHUB_APP_SUPPORT_DIR", scratch, 1)
// Explicit empty-model fixture: no installed model store or runtime is used.
let fixtureOnly = _isDebugAssertConfiguration() && ProcessInfo.processInfo.environment["VOICEHUB_RENDER_FIXTURE_ONLY"] == "1"
if fixtureOnly || ProcessInfo.processInfo.environment["VOICEHUB_RENDER_MODELS"] == "none" {
    setenv("VOICEHUB_MODELS_ROOT", scratch + "/Models", 1)
    setenv("VOICEHUB_KOKORO_MODEL", scratch + "/missing-model.onnx", 1)
    setenv("VOICEHUB_KOKORO_VOICES", scratch + "/missing-voices.bin", 1)
}
setenv("VOICEHUB_DIAGNOSTIC_LOG", scratch + "/voicehub.log", 1)
if fixtureOnly {
    setenv("VOICEHUB_WHISPER_RUNTIME_ROOT", scratch + "/Whisper", 1)
    if ProcessInfo.processInfo.environment["VOICEHUB_RENDER_SPEECH"] == nil {
        setenv("VOICEHUB_RENDER_SPEECH", "none", 1)
    }
}
// VOICEHUB_RENDER_SERVER=1 shows Settings › Local API Server switched on. The
// listener binds loopback only, on a render-only port, never the app's 8788.
// VOICEHUB_RENDER_NO_LISTENER=1 shows it switched on without binding at all;
// add VOICEHUB_RENDER_KEYS=demo for demo API keys and a just-created secret.
let renderEnvironment = ProcessInfo.processInfo.environment
if renderEnvironment["VOICEHUB_RENDER_SERVER"] == "1" || renderEnvironment["VOICEHUB_RENDER_NO_LISTENER"] == "1" {
    setenv("VOICEHUB_SERVER_ENABLED", "1", 1)
    setenv("VOICEHUB_SERVER_PORT", "18797", 1)
} else {
    setenv("VOICEHUB_SERVER_ENABLED", "0", 1)
}
defer { try? FileManager.default.removeItem(atPath: scratch) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// VOICEHUB_RENDER_APPEARANCE=light|dark pins the system appearance, so a
// Standard render does not depend on this Mac's Light/Dark setting.
switch renderEnvironment["VOICEHUB_RENDER_APPEARANCE"] {
case "light": app.appearance = NSAppearance(named: .aqua)
case "dark": app.appearance = NSAppearance(named: .darkAqua)
default: break
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "menubar" {
    let directory = args.dropFirst().first ?? "/tmp"
    RenderCheck.renderMenuBar(scale: 2, zoom: 4, to: directory)
    RenderCheck.renderMenuBar(scale: 1, zoom: 8, to: directory)
    try? FileManager.default.removeItem(atPath: scratch)  // exit() skips the defer
    exit(0)
}
if args.first == "wordmark" {
    let directory = args.dropFirst().first ?? "/tmp"
    MainActor.assumeIsolated {
        RenderCheck.renderWordmark(scale: 1, to: directory + "/wordmark-1x.png")
        RenderCheck.renderWordmark(scale: 2, to: directory + "/wordmark-2x.png")
    }
    try? FileManager.default.removeItem(atPath: scratch)  // exit() skips the defer
    exit(0)
}
if args.first == "piper" {
    let out = args.dropFirst().first ?? "/tmp/voicehub-piper-check.wav"
    let text = args.dropFirst(2).first ?? "Voice Hub is speaking with Piper."
    let ok = RenderCheck.synthesizePiper(text: text, to: out)
    try? FileManager.default.removeItem(atPath: scratch)  // exit() skips the defer
    exit(ok ? 0 : 1)
}
#if DEBUG
if args.first == "nativecapture" {
    // Native hardware probe for the capture-safety review. Isolated app-support,
    // no server bind, no model/decoder, no clipboard. A real recording exercises
    // the production input validation and DefaultRecordingCapture/EngineRecorder
    // against actual CoreAudio/AVFoundation. Mic permission determines outcome;
    // nothing grants or requests it and no credential is touched.
    func dump(_ line: String) { print(line); fflush(stdout) }
    let defaultUID = Services.defaultDeviceUID(input: true)
    let defaultUsable = Services.usableRecordingInput(uid: "")
    dump("default_input_uid=\(defaultUID ?? "<nil>")")
    dump("default_usable_device_id=\(defaultUsable.map(String.init) ?? "<nil>")")
    dump("bogus_usable_device_id=\(Services.usableRecordingInput(uid: "__voicehub_native_bogus__").map(String.init) ?? "<nil>")")
    let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
    dump("microphone_authorization=\(authorization.rawValue)")
    guard authorization == .authorized else {
        dump("capture_not_attempted=existing_microphone_authorization_required")
        try? FileManager.default.removeItem(atPath: scratch)
        exit(7)
    }
    let rec = DefaultRecordingCapture()
    let url = URL(fileURLWithPath: scratch).appendingPathComponent("native-capture.wav")
    var started = false
    if let id = defaultUsable { started = rec.start(deviceID: id, to: url) }
    dump("capture_start=\(started) isCapturing=\(rec.isCapturing)")
    var samples: [(Double, Int64)] = []
    if started {
        let t0 = ProcessInfo.processInfo.systemUptime
        for _ in 0..<6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            samples.append((round((ProcessInfo.processInfo.systemUptime - t0) * 100) / 100, rec.capturedFrames))
        }
        rec.stop()
    }
    dump("capture_samples=\(samples)")
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
    dump("capture_final_frames=\(rec.capturedFrames) hasFailed=\(rec.hasFailed) file_size=\(size?.intValue ?? -1)")
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(atPath: scratch)
    exit(0)
}
#endif
if args.first == "perf" {
    // Optional fixture: a folder whose contents are cloned into the isolated
    // app-support dir, so the timing sees a realistic folder (e.g. a copy of the
    // live one, which can hold deploy backups). Cloned on APFS: no extra space.
    if let fixture = ProcessInfo.processInfo.environment["VOICEHUB_PERF_APP_SUPPORT_FIXTURE"],
       let items = try? FileManager.default.contentsOfDirectory(atPath: fixture) {
        for item in items {
            try? FileManager.default.copyItem(atPath: fixture + "/" + item, toPath: scratch + "/" + item)
        }
    }
    let theme = args.dropFirst().first ?? "standard"
    let rounds = Int(args.dropFirst(2).first ?? "") ?? 3
    MainActor.assumeIsolated { RenderCheck.perfSettings(theme: theme, rounds: rounds) }
    try? FileManager.default.removeItem(atPath: scratch)  // exit() skips the defer
    exit(0)
}
let wantsSettings = args.first == "settings"
let wantsWindow = args.first == "window"
let recording = args.first == "recording"
let remaining = wantsSettings || wantsWindow || args.first == "popover" || recording ? Array(args.dropFirst()) : args
let theme = ["standard", "retro"].contains(remaining.first ?? "") ? remaining[0] : "standard"
let options = theme == "standard" && remaining.first != "standard" ? remaining : Array(remaining.dropFirst())
let width = CGFloat(Double(options.first ?? "") ?? 660)
let output = options.dropFirst().first ?? "/tmp/voice\(wantsSettings ? "settings" : "popover")-\(Int(width)).png"

if wantsWindow {
    RenderCheck.renderWindow(width: width, theme: theme, to: output,
                             height: CGFloat(Double(options.dropFirst(2).first ?? "") ?? 500))
} else if wantsSettings {
    RenderCheck.renderSettings(width: width, theme: theme, to: output,
                               height: CGFloat(Double(options.dropFirst(2).first ?? "") ?? 900),
                               scroll: CGFloat(Double(options.dropFirst(3).first ?? "") ?? 0))
} else {
    // A level ending in "dB" is a microphone level, shown as the meter reads it.
    let levelArg = options.dropFirst(2).first ?? ""
    let level = levelArg.lowercased().hasSuffix("db")
        ? Float(levelArg.dropLast(2)).map { RenderCheck.meterLevel(decibels: $0) } ?? 0
        : Float(levelArg) ?? 0
    if levelArg.lowercased().hasSuffix("db") { print("meter level for \(levelArg): \(level)") }
    RenderCheck.renderVoicePopover(width: width, theme: theme, recording: recording, level: level, to: output)
}

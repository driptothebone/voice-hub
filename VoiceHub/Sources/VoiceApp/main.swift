import AppKit
import VoiceCore

// Packaged-app smoke test: draw the Retro popover and settings INSIDE the real
// bundle (Bundle.main = the .app), then exit. S59: the Retro font lookup
// crashed only in the packaged app, which RenderCheck/swift test cannot see.
//   VOICEHUB_RENDER_SMOKE=/dir "Voice Hub.app/Contents/MacOS/VoiceApp"
if let dir = ProcessInfo.processInfo.environment["VOICEHUB_RENDER_SMOKE"] {
    let scratch = dir + "/support"
    try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
    setenv("VOICEHUB_APP_SUPPORT_DIR", scratch, 1)
    setenv("VOICEHUB_DIAGNOSTIC_LOG", scratch + "/voicehub.log", 1)
    setenv("VOICEHUB_SERVER_ENABLED", "0", 1)
    NSApplication.shared.setActivationPolicy(.accessory)
    RenderCheck.renderVoicePopover(width: 660, theme: "retro", to: dir + "/popover-retro.png")
    RenderCheck.renderSettings(width: 660, theme: "retro", to: dir + "/settings-retro.png")
    print("render-smoke: ok")
    exit(0)
}

let app = NSApplication.shared
let delegate = VoiceAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

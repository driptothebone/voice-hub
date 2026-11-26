import Foundation

/// How human-readable output names the machine Voice Hub runs on: "this Mac"
/// on macOS, "this computer" on Linux (the headless voice-hub-server). Only
/// prose uses it; JSON keys and values never change with the platform.
enum CLIPlatform {
    #if os(Linux)
    /// On Linux the command is installed with the server; no app links it.
    public static let linksCommandLineTool = false
    /// The speech-server list (#103) is the Mac app's: `servers` is Mac-only.
    public static let managesSpeechServers = false
    static let thisMachine = "this computer"
    static let thisMachineTitle = "This computer"
    static let sameMachine = "same-computer"
    static let sameMachineTitle = "Same-computer"
    #else
    /// The app links its bundled command as ~/.local/bin/voice-hub (#101).
    public static let linksCommandLineTool = true
    public static let managesSpeechServers = true
    static let thisMachine = "this Mac"
    static let thisMachineTitle = "This Mac"
    static let sameMachine = "same-Mac"
    static let sameMachineTitle = "Same-Mac"
    #endif
}

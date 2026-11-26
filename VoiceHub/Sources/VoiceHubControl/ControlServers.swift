import Foundation

/// `voice-hub servers …` (#103): the Mac app's list of speech servers
/// (Settings → Models → Speech servers) on the control channel. The command,
/// the Mac app and the Linux server all read this one table.
public enum ControlServers {
    /// Every `servers.*` control command.
    public static let commands = [
        "servers.list", "servers.found", "servers.add", "servers.pair_again", "servers.rename", "servers.move",
        "servers.address_add", "servers.address_remove", "servers.remove", "servers.remove_key", "servers.reset",
        "servers.check",
    ]

    /// The answer on Linux: the list, its keys (the macOS Keychain) and
    /// looking on the network (Bonjour) are parts of the Mac app. Nothing is
    /// read, sent or changed.
    public static let macOnly = ControlError(
        .unavailable,
        "voice-hub servers is Mac-only: the speech-server list, its keys (macOS Keychain) and finding servers on the network (Bonjour) are part of the Mac app. Nothing was read, sent or changed.",
        hint: "This Linux voice-hub-server is a speech server itself. To let a Mac use it, run here: voice-hub --yes pair <mac-name>, then add it on the Mac with voice-hub --yes servers add.",
        details: ["platform": "linux"])
}

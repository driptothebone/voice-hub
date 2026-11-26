import Foundation
import VoiceHubControl

/// Settings → Agents → the `voice-hub` command row (#101): what it says and
/// which button it offers for the state of `~/.local/bin/voice-hub`. Pure, so
/// it is tested without a window; the link rules are `CommandLineToolLink`'s.
struct CommandLineToolSettings: Equatable {
    enum Action: Equatable { case install, remove, none }

    /// An English key of Localizable.strings (EN and FR).
    let detailKey: String
    let action: Action
    let warning: Bool

    static func make(state: CommandLineToolLink.State, removedByUser: Bool, toolExists: Bool) -> CommandLineToolSettings {
        switch state {
        case .linked:
            return Self(detailKey: "Linked to this app. Voice Hub made it by itself; you can remove it.", action: .remove, warning: false)
        case .otherCopy(_, let present):
            guard toolExists else { return noTool }
            return present
                ? Self(detailKey: "Runs another copy of Voice Hub. Install links this copy instead.", action: .install, warning: false)
                : Self(detailKey: "Points to a copy of Voice Hub that is gone. Voice Hub fixes it at its next launch, or click Install.",
                       action: .install, warning: true)
        case .missing:
            guard toolExists else { return noTool }
            return removedByUser
                ? Self(detailKey: "You removed it, so Voice Hub leaves it removed. Install puts it back.", action: .install, warning: false)
                : Self(detailKey: "Not linked yet. Voice Hub links it when it starts, or click Install.", action: .install, warning: false)
        case .foreign:
            return Self(detailKey: "Another program's file is there. Voice Hub leaves it alone; move it away to use this command.",
                        action: .none, warning: true)
        }
    }

    static let noTool = Self(detailKey: "This build has no bundled command to link.", action: .none, warning: false)

    /// This app's row right now (a few lstat calls; fine on the main thread).
    static func current(_ link: CommandLineToolLink = .forThisApp()) -> CommandLineToolSettings {
        make(state: link.state(), removedByUser: link.removedByUser, toolExists: link.toolExists)
    }

    /// The words for a refused Install or Remove.
    static func failureKey(_ kind: CommandLineToolLink.Failure.Kind) -> String {
        switch kind {
        case .foreign: return "Another program's file is there. Voice Hub leaves it alone; move it away to use this command."
        case .noTool: return "This build has no bundled command to link."
        case .failed: return "Could not change the link. Check the permissions of ~/.local/bin."
        }
    }
}

extension CommandLineToolLink {
    /// This app's link: its bundled `Contents/MacOS/voice-hub`, the user's home.
    static func forThisApp(bundlePath: String = Bundle.main.bundleURL.path, home: String = Paths.home) -> CommandLineToolLink {
        CommandLineToolLink(home: home, toolPath: toolPath(appPath: bundlePath))
    }
}

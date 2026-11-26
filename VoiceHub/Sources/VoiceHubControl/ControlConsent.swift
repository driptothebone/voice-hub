import Foundation

/// Commands that hand out a secret or grant control (#101). Like destructive
/// commands they need the CLI's `--yes`, and `confirm: true` on the wire; an
/// agent must ask the user first. The `voice-hub` command and the app (the
/// control channel's router) both read this one table, so a direct socket
/// client cannot skip the check either.
public enum ControlConsent {
    /// The first words of every refusal, and the line in each gated command's `--help`.
    public static let checkFirst = "This shares a secret / grants control: check with the user first."

    /// The `--help` line of a gated command.
    public static let helpLine = checkFirst + " Needs --yes."

    /// Control commands that always need consent, with what they do.
    public static let commands: [String: String] = [
        "keys.create": "It creates an API key and hands out its secret.",
        "pairing.open": "It hands out a one-time pairing code (and link) that gets a device its own key, and lets new devices reach the pairing route while the code waits. A name that is already paired is paired again: its old key stops working when the new code is used.",
        // #103: the Mac's list of speech servers.
        "servers.add": "It sends a one-time pairing code to a speech server (or saves a key you give it), keeps the key that comes back in this Mac's Keychain, and runs this Mac's speech on the speech servers.",
        "servers.pair_again": "It sends a one-time pairing code to a speech server (or saves a key you give it) and replaces this Mac's key for that server in the Keychain.",
        "servers.remove": "It removes a speech server from this Mac's list and deletes this Mac's key for it from the Keychain.",
    ]

    /// `settings.set` keys that open access, and the value that opens it.
    public static let accessSettings: [String: Bool] = [
        "network.api": true,
        "network.lan": true,
        "network.tailscale": true,
        "network.require_key_local": false,
    ]

    /// What turning an access setting to its opening value does.
    public static let settingEffects: [String: String] = [
        "network.api": "It turns on the HTTP API, which programs on this computer can use without a key.",
        "network.lan": "It lets devices on the local network reach the HTTP API.",
        "network.tailscale": "It lets devices on your Tailscale network reach the HTTP API.",
        "network.require_key_local": "It lets programs on this computer use the HTTP API without a key.",
    ]

    /// Whether `settings.set key value` needs consent: the key is an access
    /// setting and the value does not plainly turn it the closing way. A
    /// value that is not a boolean at all is refused here too (the settings
    /// registry would refuse it anyway), so no spelling can slip through.
    public static func settingNeedsConsent(key: String, value: JSONValue) -> Bool {
        guard let opening = accessSettings[normalizedKey(key)] else { return false }
        return bool(value) != !opening
    }

    /// The effect sentence for a gated `settings.set`, or nil when it is not gated.
    public static func settingEffect(key: String, value: JSONValue) -> String? {
        guard settingNeedsConsent(key: key, value: value) else { return nil }
        return settingEffects[normalizedKey(key)]
    }

    /// How the settings registry finds a key (`SettingsRegistry.definition`).
    public static func normalizedKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// A boolean as a user types it, with the exact rules of the settings
    /// registry (`SettingValue.bool` calls this).
    public static func bool(_ value: JSONValue) -> Bool? {
        switch value {
        case .bool(let flag): return flag
        case .number(let number): return number == 1 ? true : number == 0 ? false : nil
        case .string(let text):
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "on", "true", "yes", "1": return true
            case "off", "false", "no", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// The refusal for a gated command run without `--yes` (exit 6).
    public static func refusal(_ effect: String) -> ControlError {
        ControlError(.confirmationRequired, "\(checkFirst) \(effect) Once the user agrees, run it again with --yes.",
                     hint: "Ask the user first. Add --yes only after they said yes.",
                     details: ["consent": "shares_secret_or_grants_control"])
    }
}

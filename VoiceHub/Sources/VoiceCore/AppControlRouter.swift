import Foundation
import VoiceHubControl

/// Runs one control-channel command. Called on a background queue; touch
/// `VoiceAppState` only through `ControlCall.onMain`. Must reply exactly once.
typealias ControlCommandHandler = (ControlCall) -> Void

/// One control request as a command handler sees it.
struct ControlCall {
    let request: ControlRequest
    let body: Data
    let reply: ControlReplier
    weak var appState: VoiceAppState?

    var args: JSONValue { request.args }

    /// Runs `work` on the main queue with the live app state. Replies
    /// `internal` if the app state is gone (the app is quitting).
    func onMain(_ work: @escaping (VoiceAppState) -> Void) {
        let reply = reply
        DispatchQueue.main.async { [weak appState] in
            guard let appState else {
                reply.fail(.internalError, "Voice Hub is shutting down.")
                return
            }
            work(appState)
        }
    }

    // MARK: Arguments

    func string(_ key: String) -> String? { args[key]?.stringValue }
    func int(_ key: String) -> Int? { args[key]?.intValue }
    func bool(_ key: String) -> Bool? { args[key]?.boolValue }

    /// A required, non-empty string argument; replies `invalid_argument` and
    /// returns nil when it is missing.
    func requiredString(_ key: String) -> String? {
        guard let value = string(key), !value.isEmpty else {
            reply.fail(.invalidArgument, "Missing \(key).")
            return nil
        }
        return value
    }

    /// Destructive commands need `confirm: true` as well as the CLI's `--yes`.
    /// Replies `confirmation_required` and returns false when it is missing.
    func confirmed() -> Bool {
        guard bool("confirm") == true else {
            reply.fail(.confirmationRequired, "This removes data. Confirm it with --yes.",
                       hint: "Run the command again with --yes.")
            return false
        }
        return true
    }

    /// Commands that share a secret or grant control (#101) need
    /// `confirm: true` (the CLI's `--yes`, given only after the user agreed).
    /// Replies `confirmation_required` with "check with the user first" and
    /// returns false when it is missing, before anything is done.
    func consented(_ effect: String) -> Bool {
        guard bool("confirm") == true else {
            reply.fail(ControlConsent.refusal(effect))
            return false
        }
        return true
    }
}

/// The command table: each work area registers its own handlers in its own
/// file, so the router itself never changes when a command is added.
enum AppControlRouter {
    static let handlers: [String: ControlCommandHandler] = {
        var table: [String: ControlCommandHandler] = [:]
        #if os(Linux)
        // The headless Linux server: app info, status, doctor, the API
        // pass-through, keys, network status, the model manager and the
        // settings that apply to a server. No dictation or read-aloud.
        let groups: [[String: ControlCommandHandler]] = [
            HeadlessControlCommands.handlers,
            KeysControlCommands.handlers,
            ModelsControlCommands.handlers,
            SettingsControlCommands.handlers,
            // #103: the speech-server list is the Mac app's; each servers.* says so.
            Dictionary(uniqueKeysWithValues: ControlServers.commands.map { name -> (String, ControlCommandHandler) in
                (name, { call in call.reply.fail(ControlServers.macOnly) })
            }),
        ]
        #else
        let groups: [[String: ControlCommandHandler]] = [
            CoreControlCommands.handlers,
            KeysControlCommands.handlers,
            ModelsControlCommands.handlers,
            SettingsControlCommands.handlers,
            DictationControlCommands.handlers,
            ServersControlCommands.handlers,
        ]
        #endif
        for group in groups {
            table.merge(group) { first, _ in first }
        }
        return table
    }()

    static var commandNames: [String] { handlers.keys.sorted() }

    static func dispatch(_ incoming: ControlIncoming, reply: ControlReplier, appState: VoiceAppState?) {
        guard let handler = handlers[incoming.request.cmd] else {
            reply.fail(.unknownCommand, "Unknown command \(incoming.request.cmd).",
                       hint: "Update the voice-hub command to match this app, or run voice-hub --help.",
                       details: ["available": .array(commandNames.map(JSONValue.string))])
            return
        }
        handler(ControlCall(request: incoming.request, body: incoming.body, reply: reply, appState: appState))
    }
}

/// Canonical codes from whisper.cpp's g_lang table at the runtime pin
/// a8d002cfd879315632a579e73f0148d06959de36 (src/whisper.cpp).
/// This API allowlist is broader than the four choices offered in Settings.
enum WhisperLanguages {
    static let codes = Set("en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur hr bg lt la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk sq sw gl mr pa si km sn yo so af oc ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su yue".split(separator: " ").map(String.init))

    static func supports(_ code: String) -> Bool { code == "auto" || codes.contains(code) }
}

/// The dictation languages Voice Hub offers (Settings → Speech to Text).
enum DictationLanguages {
    static let defaultCode = "auto"
    static let all: [(code: String, name: String)] = [("auto", "Auto-detect"), ("en", "English"), ("fr", "French"), ("es", "Spanish")]

    /// Fresh installs detect automatically; saved and per-request choices win.
    static func resolve(requested: String? = nil, saved: String? = nil) -> String {
        requested ?? saved ?? defaultCode
    }
    static var codes: [String] { all.map(\.code) }
}

/// ISO-8601 UTC timestamps for control results.
enum ControlTime {
    static func string(_ date: Date?) -> JSONValue {
        guard let date else { return .null }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return .string(formatter.string(from: date))
    }

    static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

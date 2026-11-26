import Foundation
import VoiceHubControl

extension DoctorPermissions {
    /// How to get the macOS microphone prompt. `steps` are the commands that
    /// must run first, because a dictation (which shows the prompt) can't start
    /// without a downloaded Whisper model and Whisper switched on.
    static func microphonePromptStep(after steps: [String]) -> String {
        let prompt = "a dictation (voice-hub dictation start, or the dictation shortcut) and click Allow when macOS asks"
        guard !steps.isEmpty else { return "Start \(prompt)" }
        return "First run \(steps.joined(separator: " and ")), then start \(prompt)"
    }
}

// MARK: - Issues

/// One thing the doctor report says needs attention. `action` severity means
/// a person has to click something in macOS (the CLI exits 7); `warning`
/// means something doesn't work but a voice-hub command can fix it; `info` is
/// worth knowing.
struct DoctorIssue: Equatable {
    enum Severity: String { case action, warning, info }

    let id: String
    let severity: Severity
    let message: String
    let action: String?

    var json: JSONValue {
        ["id": .string(id), "severity": .string(severity.rawValue), "message": .string(message),
         "action": .optional(action)]
    }
}

/// Computes the doctor issues from the report's own JSON (spec shapes), so the
/// rules are tested with sample documents and never drift from what the report
/// shows. Sections that are empty (`{}`) produce no issues.
///
/// Severity (integrator decision D2): only a microphone that is denied or
/// restricted is `action`, because only a person can change that in System
/// Settings. Everything else is fixed with a voice-hub command or is an
/// optional convenience, so it is a `warning` or `info`.
enum DoctorIssues {
    static func compute(permissions: JSONValue, models: JSONValue, network: JSONValue,
                        dictation: JSONValue) -> [DoctorIssue] {
        let model = modelIssues(models)
        let speech = dictationIssues(dictation, noSTTModel: model.noSTTModel)
        // The microphone prompt appears only once a dictation can start.
        return permissionIssues(permissions, firstSteps: model.firstSteps + speech.firstSteps)
            + model.issues + speech.issues + networkIssues(network, permissions: permissions)
    }

    // MARK: Permissions

    private static func permissionIssues(_ permissions: JSONValue, firstSteps: [String]) -> [DoctorIssue] {
        var issues: [DoctorIssue] = []
        func status(_ key: String) -> String? { permissions[key]?["status"]?.stringValue }
        func action(_ key: String) -> String? { permissions[key]?["action"]?.stringValue }

        switch status("microphone") {
        case "denied":
            issues.append(DoctorIssue(id: "microphone", severity: .action,
                                      message: "Voice Hub isn't allowed to use the microphone, so dictation can't start.",
                                      action: action("microphone")))
        case "restricted":
            issues.append(DoctorIssue(id: "microphone", severity: .action,
                                      message: "Microphone access is restricted on this Mac, so dictation can't start.",
                                      action: action("microphone")))
        case "not_determined":
            // Nothing is wrong yet: macOS asks the first time you dictate.
            issues.append(DoctorIssue(id: "microphone", severity: .info,
                                      message: "macOS hasn't asked about the microphone yet. It will ask the first time you dictate; approve it then.",
                                      action: firstSteps.isEmpty ? action("microphone")
                                          : DoctorPermissions.microphonePromptStep(after: firstSteps)))
        default:
            break
        }
        // Accessibility and Automation are optional conveniences (docs/PERMISSIONS.md):
        // dictation still works without them, so they never need a person.
        if status("accessibility") == "not_granted" {
            issues.append(DoctorIssue(id: "accessibility", severity: .info,
                                      message: "Without Accessibility, Voice Hub can't type transcripts straight into apps or check it is still the right place; it pastes from the clipboard instead.",
                                      action: action("accessibility")))
        }
        switch status("automation") {
        case "denied":
            issues.append(DoctorIssue(id: "automation", severity: .warning,
                                      message: "Voice Hub isn't allowed to control System Events, so it can't paste transcripts or copy a selection to read aloud.",
                                      action: action("automation")))
        case "not_determined":
            issues.append(DoctorIssue(id: "automation", severity: .info,
                                      message: "macOS will ask to let Voice Hub control System Events the first time it pastes.",
                                      action: action("automation")))
        default:
            break
        }
        return issues
    }

    // MARK: Models

    /// The model issues, the commands that must run before a dictation can
    /// start, and whether no speech-to-text model is downloaded at all.
    private static func modelIssues(_ models: JSONValue)
        -> (issues: [DoctorIssue], firstSteps: [String], noSTTModel: Bool) {
        var issues: [DoctorIssue] = []
        var firstSteps: [String] = []
        let allModels = models["models"]?.arrayValue ?? []
        let sttModels = allModels.filter { $0["kind"]?.stringValue == "stt" }
        func modelID(_ model: JSONValue) -> String { model["id"]?.stringValue ?? "?" }
        func isInstalled(_ model: JSONValue) -> Bool { model["installed"]?.boolValue == true }
        let installed = sttModels.filter(isInstalled)
        let noSTTModel = !sttModels.isEmpty && installed.isEmpty
        // A model added by hand is listed only while it is on disk, so once it
        // is removed the selection is known only from `selected_stt`.
        let listedSelection = sttModels.first { $0["selected"]?.boolValue == true }
        let selectedID = listedSelection.map(modelID) ?? models["selected_stt"]?.stringValue
        let defaultID = STTModel.largeV3.rawValue

        if noSTTModel {
            // Download the selected model (every listed model that isn't
            // installed is one Voice Hub downloads), else large-v3.
            let target = listedSelection ?? sttModels.first { modelID($0) == defaultID }
            let id = target.map(modelID) ?? defaultID
            let title = target?["title"]?.stringValue ?? ManagedModel.whisperTitle(id)
            let size = target?["bytes"]?.intValue.map { String(format: "%.1f GB ", Double($0) / 1_000_000_000) } ?? ""
            var message = "No dictation model is downloaded, so dictation can't start. \(title) is a one-time \(size)download."
            firstSteps.append("voice-hub models download \(id)")
            if let selectedID, selectedID != id {
                message += " The selected model \(selectedID) isn't one Voice Hub downloads, so pick \(id) afterwards."
                firstSteps.append("voice-hub settings set stt.model \(id)")
            }
            issues.append(DoctorIssue(id: "stt_model", severity: .warning, message: message,
                                      action: "voice-hub models download \(id)"))
        } else if let selectedID, let other = installed.first,
                  !installed.contains(where: { modelID($0) == selectedID }) {
            let pick = "voice-hub settings set stt.model \(modelID(other))"
            if listedSelection != nil {
                issues.append(DoctorIssue(id: "stt_model", severity: .warning,
                                          message: "The selected dictation model \(selectedID) isn't downloaded. Download it, or pick an installed model with: \(pick)",
                                          action: "voice-hub models download \(selectedID)"))
                firstSteps.append("voice-hub models download \(selectedID)")
            } else {
                issues.append(DoctorIssue(id: "stt_model", severity: .warning,
                                          message: "The selected dictation model \(selectedID) is no longer on this Mac.",
                                          action: pick))
                firstSteps.append(pick)
            }
        }
        for model in allModels where isInstalled(model) && model["verified"]?.boolValue == false {
            let id = modelID(model)
            let title = model["title"]?.stringValue ?? id
            // `models repair` refuses a file that ships inside the app.
            let insideApp = model["downloadable"]?.boolValue == false
            issues.append(DoctorIssue(id: "model_\(id)", severity: .warning,
                                      message: "The \(title) file changed or failed its last check.",
                                      action: insideApp ? "It ships inside the app: install Voice Hub again to replace it."
                                                        : "voice-hub models repair \(id)"))
        }
        return (issues, firstSteps, noSTTModel)
    }

    // MARK: Dictation

    /// The dictation issues and the commands that must run before a dictation
    /// can start.
    private static func dictationIssues(_ dictation: JSONValue, noSTTModel: Bool)
        -> (issues: [DoctorIssue], firstSteps: [String]) {
        if dictation["whisper_enabled"]?.boolValue == false {
            // The saved switch is off. With no model yet, the stt_model issue's
            // download comes first; Whisper then stays off until enabled.
            let enable = "voice-hub models enable whisper"
            let message = noSTTModel
                ? "Speech to text is turned off, and stays off after a model is downloaded."
                : "Speech to text is turned off."
            return ([DoctorIssue(id: "dictation", severity: .info, message: message, action: enable)], [enable])
        }
        guard let shortcutValue = dictation["shortcut"] else { return ([], []) }
        if let shortcut = shortcutValue.stringValue {
            // No Whisper model: the shortcuts are off on purpose until one is
            // downloaded (the stt_model issue says so), so "not registered" is
            // not a conflict with another app.
            guard dictation["registered"]?.boolValue == false, !noSTTModel else { return ([], []) }
            return ([DoctorIssue(id: "dictation_shortcut", severity: .warning,
                                 message: "The dictation shortcut \(shortcut) couldn't be registered. Another app may be using it.",
                                 action: "voice-hub settings set shortcuts.dictation.1 \(replacementShortcut(for: shortcut))")],
                    [])
        }
        guard shortcutValue.isNull else { return ([], []) }
        return ([DoctorIssue(id: "dictation_shortcut", severity: .info, message: "No dictation shortcut is set.",
                             action: "voice-hub settings set shortcuts.dictation.1 F16")], [])
    }

    /// A shortcut to suggest instead of `taken` (as `HotkeyConfig.display`
    /// shows it), which couldn't be registered: cmd+shift+d, unless that is
    /// the one that failed.
    static func replacementShortcut(for taken: String) -> String {
        let usual = "cmd+shift+d"
        #if canImport(Carbon)
        guard let failed = try? ShortcutParser.parse(taken),
              failed == (try? ShortcutParser.parse(usual)) else { return usual }
        return "ctrl+shift+d"
        #else
        return usual   // no global shortcuts on Linux
        #endif
    }

    // MARK: Network

    private static func networkIssues(_ network: JSONValue, permissions: JSONValue) -> [DoctorIssue] {
        var issues: [DoctorIssue] = []
        if network["api"]?["state"]?.stringValue == "failed" {
            let error = network["api"]?["error"]?.stringValue
            issues.append(DoctorIssue(id: "api", severity: .warning,
                                      message: "The local API server couldn't start" + (error.map { ": \($0)" } ?? "."),
                                      action: "Pick a free port: voice-hub network port <number>"))
        }
        let remote: [(key: String, label: String)] = [("lan", "Local network"), ("tailscale", "Tailscale")]
        var remoteOpen = false
        for (key, label) in remote {
            guard network[key]?["switch"]?.boolValue == true else { continue }
            if network[key]?["open"]?.boolValue == true { remoteOpen = true; continue }
            switch network[key]?["reason"]?.stringValue {
            case "no_keys":
                issues.append(DoctorIssue(id: "\(key)_closed", severity: .warning,
                                          message: "\(label) access is on but closed: no device is paired yet.",
                                          action: "voice-hub --yes pair <name>"))
            case "api_off":
                issues.append(DoctorIssue(id: "\(key)_closed", severity: .warning,
                                          message: "\(label) access is on but the API server is off.",
                                          action: "voice-hub --yes network api on"))
            case "failed":
                issues.append(DoctorIssue(id: "\(key)_closed", severity: .warning,
                                          message: "\(label) access is on but couldn't open.", action: nil))
            default:
                break
            }
        }
        if remoteOpen, permissions["firewall"]?["status"]?.stringValue == "on" {
            issues.append(DoctorIssue(id: "firewall", severity: .info,
                                      message: "The macOS firewall is on. If other devices can't connect, allow Voice Hub to accept incoming connections.",
                                      action: "System Settings → Network → Firewall → Options → Voice Hub → Allow incoming connections"))
        }
        #if !os(Linux)
        if network["lan"]?["open"]?.boolValue == true {
            issues.append(DoctorIssue(id: "local_network", severity: .info,
                                      message: "macOS can block local network access without saying so, and apps can't check it.",
                                      action: "If devices on your network can't connect: System Settings → Privacy & Security → Local Network → turn on Voice Hub"))
        }
        #endif
        return issues
    }
}

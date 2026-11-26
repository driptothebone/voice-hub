import ApplicationServices
import AVFoundation
import CoreServices
import Foundation
import VoiceHubControl

// The doctor report's permission checks (spec §3 `doctor`). They run inside
// the app because macOS approvals belong to the app, not to the voice-hub
// command. Nothing here ever asks macOS to show a prompt.
extension VoiceAppState {
    /// The `permissions` object of the doctor report. Calls `completion` on main.
    func permissionsJSON(completion: @escaping (JSONValue) -> Void) {
        let microphone = DoctorPermissions.microphone(AVCaptureDevice.authorizationStatus(for: .audio))
        let accessibility = DoctorPermissions.accessibility(trusted: AXIsProcessTrusted())
        DispatchQueue.global(qos: .userInitiated).async {
            // The slow checks run side by side, each capped at 2 s.
            let group = DispatchGroup()
            let lock = NSLock()
            var automation: OSStatus?
            var globalState: String?
            var stealthMode: String?
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                let status: OSStatus? = DoctorPermissions.capped(seconds: 2, fallback: nil) {
                    DoctorPermissions.automationStatus(bundleID: DoctorPermissions.automationTargetBundleID)
                }
                lock.lock(); automation = status; lock.unlock()
            }
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                let output = DoctorPermissions.toolOutput(DoctorPermissions.firewallTool, ["--getglobalstate"])
                lock.lock(); globalState = output; lock.unlock()
            }
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                let output = DoctorPermissions.toolOutput(DoctorPermissions.firewallTool, ["--getstealthmode"])
                lock.lock(); stealthMode = output; lock.unlock()
            }
            group.wait()
            lock.lock()
            let report = DoctorPermissions.report(
                microphone: microphone, accessibility: accessibility, automation: automation,
                firewallOutput: globalState, stealthOutput: stealthMode,
                serverKeySaved: SpeechServerSettingsStore().load().servers.contains {
                    KeychainServerKeyStore.shared.hasKey(server: $0.keyAccount)
                })
            lock.unlock()
            DispatchQueue.main.async { completion(report) }
        }
    }
}

/// Status mapping and the exact human step for each macOS approval. The
/// mapping functions are pure (tested with sample values); only
/// `automationStatus` and `toolOutput` talk to the system.
enum DoctorPermissions {
    static let automationTargetBundleID = "com.apple.systemevents"
    static let firewallTool = "/usr/libexec/ApplicationFirewall/socketfilterfw"

    // MARK: Microphone

    static func microphone(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "granted"
        case .denied: return "denied"
        case .notDetermined: return "not_determined"
        case .restricted: return "restricted"
        @unknown default: return "not_determined"
        }
    }

    static func microphoneAction(_ status: String) -> String? {
        switch status {
        case "denied":
            return "System Settings → Privacy & Security → Microphone → turn on Voice Hub"
        case "not_determined":
            return microphonePromptStep(after: [])
        case "restricted":
            return "Microphone access is blocked by a device profile or Screen Time. Ask whoever manages this Mac to allow it for Voice Hub"
        default:
            return nil
        }
    }

    // MARK: Accessibility

    static func accessibility(trusted: Bool) -> String { trusted ? "granted" : "not_granted" }

    static func accessibilityAction(_ status: String) -> String? {
        status == "granted" ? nil : "System Settings → Privacy & Security → Accessibility → turn on Voice Hub"
    }

    // MARK: Automation (System Events)

    /// `AEDeterminePermissionToAutomateTarget` result → status. nil means the
    /// check timed out.
    static func automation(_ status: OSStatus?) -> String {
        switch status {
        case noErr: return "granted"
        case -1743: return "denied"           // errAEEventNotPermitted
        case -1744: return "not_determined"   // errAEEventWouldRequireUserConsent
        default: return "unknown"             // -600 procNotFound: System Events isn't running
        }
    }

    static func automationAction(_ status: String) -> String? {
        switch status {
        case "denied":
            return "System Settings → Privacy & Security → Automation → Voice Hub → turn on System Events"
        case "not_determined":
            // With Accessibility on, a dictation is typed in directly and never
            // asks; only a clipboard paste or copying a selection does.
            return "Click OK when macOS asks to let Voice Hub control System Events. It asks the first time Voice Hub pastes a transcript from the clipboard or copies a selection to read aloud"
        default:
            return nil
        }
    }

    static func automationNote(_ status: OSStatus?) -> String? {
        switch status {
        case nil:
            return "The check timed out."
        case -600:
            return "System Events isn't running, so this can't be checked now. macOS asks the first time Voice Hub pastes or copies a selection."
        case noErr, -1743, -1744:
            return nil
        default:
            return "macOS didn't say (status \(status ?? 0))."
        }
    }

    /// Asks macOS whether this app may send Apple events to `bundleID`,
    /// without ever prompting. May block; call off main (see `capped`).
    static func automationStatus(bundleID: String) -> OSStatus {
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        let created = bytes.withUnsafeBufferPointer { buffer in
            AECreateDesc(DescType(typeApplicationBundleID), buffer.baseAddress, buffer.count, &target)
        }
        guard created == noErr else { return OSStatus(created) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard),
                                                     AEEventID(typeWildCard), false)
    }

    // MARK: Firewall

    /// `socketfilterfw --getglobalstate` output → on / off / unknown.
    static func firewallState(_ output: String?) -> String {
        let text = (output ?? "").lowercased()
        if text.contains("state = 0") || text.contains("disabled") || text.contains("is off") { return "off" }
        if text.contains("state = 1") || text.contains("state = 2") || text.contains("enabled")
            || text.contains("is on") { return "on" }
        return "unknown"
    }

    /// `socketfilterfw --getstealthmode` output → true / false / nil.
    static func stealthMode(_ output: String?) -> Bool? {
        let text = (output ?? "").lowercased()
        if text.contains("disabled") || text.contains("is off") { return false }
        if text.contains("enabled") || text.contains("is on") { return true }
        return nil
    }

    static func firewallNote(state: String, stealth: Bool?) -> String? {
        switch state {
        case "on":
            var note = "If you turn on Local network or Tailscale access and other devices can't connect, "
                + "allow Voice Hub in System Settings → Network → Firewall → Options."
            if stealth == true {
                note += " Stealth mode is on, so blocked connections get no answer at all."
            }
            return note
        case "off":
            return nil
        default:
            return "Voice Hub couldn't read the firewall state."
        }
    }

    // MARK: Report

    /// `serverKeySaved`: whether a token of any speech server in the list is
    /// in the Keychain (presence only; the report never contains a token).
    static func report(microphone: String, accessibility: String, automation: OSStatus?,
                       firewallOutput: String?, stealthOutput: String?, serverKeySaved: Bool = false) -> JSONValue {
        let automationStatus = Self.automation(automation)
        let firewall = firewallState(firewallOutput)
        let stealth = firewall == "unknown" ? nil : stealthMode(stealthOutput)
        let keychain: JSONValue = serverKeySaved
            ? ["status": "used", "note": "Voice Hub keeps one Keychain item per speech server: the token that server issued for this Mac."]
            : ["status": "not_used", "note": "Voice Hub keeps no passwords or keys in the Keychain."]
        return [
            "microphone": ["status": .string(microphone), "action": .optional(microphoneAction(microphone))],
            "accessibility": ["status": .string(accessibility), "action": .optional(accessibilityAction(accessibility))],
            "automation": [
                "status": .string(automationStatus),
                "action": .optional(automationAction(automationStatus)),
                "note": .optional(automationNote(automation)),
            ],
            "local_network": [
                "status": "unknown",
                "note": "macOS doesn't let apps check this. If devices on your network can't reach Voice Hub, open System Settings → Privacy & Security → Local Network and turn on Voice Hub.",
            ],
            "firewall": [
                "status": .string(firewall),
                "stealth": stealth.map(JSONValue.bool) ?? .null,
                "note": .optional(firewallNote(state: firewall, stealth: stealth)),
            ],
            "gatekeeper": ["status": "passed", "note": "The app is running, so macOS already allowed it to open."],
            "keychain": keychain,
        ]
    }

    // MARK: Running the checks

    /// Runs `work` on another queue and waits at most `seconds`; a late answer
    /// is dropped and `fallback` returned. Call off main.
    static func capped<T>(seconds: TimeInterval, fallback: T, _ work: @escaping () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var value = fallback
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            lock.lock(); value = result; lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success else { return fallback }
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// Standard output of a short read-only system tool, or nil when it is
    /// missing, fails to start or takes longer than `timeout`. Call off main.
    static func toolOutput(_ path: String, _ arguments: [String], timeout: TimeInterval = 2) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }
}

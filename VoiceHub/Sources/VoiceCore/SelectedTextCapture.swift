import Foundation

/// Selection capture can fail before there is any text to inspect. Keep that
/// distinction all the way to the UI; an empty string is not a permission error.
enum SelectionCapturePermission: Hashable {
    case accessibility, automation

    var message: String {
        switch self {
        case .accessibility: return L("Speak Selection needs Accessibility permission.")
        case .automation: return L("Speak Selection needs Automation permission for System Events.")
        }
    }

    var settingsButtonTitle: String {
        switch self {
        case .accessibility: return L("Open Accessibility Settings")
        case .automation: return L("Open Automation Settings")
        }
    }

    var settingsURL: URL {
        let pane = self == .accessibility ? "Privacy_Accessibility" : "Privacy_Automation"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

enum SelectedTextCaptureResult: Equatable {
    case text(String)
    case permissionBlocked(SelectionCapturePermission)
    case failed

    /// Pure seam for fake NSAppleScript errors: no AX query or system prompt.
    static func classify(text: String, accessibilityTrusted: Bool,
                         appleScriptError: NSDictionary?) -> Self {
        let code = (appleScriptError?["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue
        // Prefer a specific Automation denial even if AX trust also changed.
        if code == -1743 { return .permissionBlocked(.automation) }
        if !accessibilityTrusted || code == 1002 { return .permissionBlocked(.accessibility) }
        if appleScriptError != nil { return .failed }
        return .text(text)
    }
}

/// Process-lifetime, not persisted: a denied permission must not prompt on each
/// click. Tests exercise this gate with no real permission requests.
struct SelectionCapturePromptGate {
    private var requested: Set<SelectionCapturePermission> = []

    mutating func shouldPrompt(for permission: SelectionCapturePermission) -> Bool {
        requested.insert(permission).inserted
    }
}

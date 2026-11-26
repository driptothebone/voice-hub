import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// State shared between Voice Hub (the app) and the Voice Hub widget.
///
/// We deliberately do NOT use an App Group here: on macOS the
/// `com.apple.security.application-groups` entitlement requires a provisioning
/// profile (paid Apple Developer Program), and this app signs with a local
/// self-signed identity. Instead — exactly like the rest of this codebase's
/// cross-process IPC (ModelEnabledWatcher) — we use plain JSON files in a fixed
/// Application Support directory. The app is non-sandboxed (writes/reads freely);
/// the widget extension ships WITHOUT a sandbox entitlement so it can read the
/// same path. If a future Developer Program enrolment happens, this can be
/// swapped for an App Group container (the entitlement files are kept in Xcode/).
///
/// Two files, each one-directional:
///   • status.json  — APP writes, WIDGET reads  (dictation status + last text)
///   • command.json — WIDGET writes, APP reads   (e.g. "toggle dictation")
public struct VoiceWidgetStatus: Codable {
    public var status: String   // "idle" | "recording" | "transcribing"
    public var lastText: String
    public var updatedAt: Double

    public static let empty = VoiceWidgetStatus(status: "idle", lastText: "", updatedAt: 0)
}

public enum VoiceWidgetBridge {
    public static let widgetKind = "VoiceWidget"

    /// Source-only builds do not package the widget and must not persist a
    /// transcript snapshot for an extension that is not present.
    public static var isPackaged: Bool {
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(
            atPath: plugIns.appendingPathComponent("VoiceWidget.appex").path
        )
    }

    /// `<real-home>/Library/Application Support/VoiceHub`, shared by the app and
    /// the widget. The widget is sandboxed (macOS requires it for WidgetKit to
    /// register the extension), so `FileManager`/`NSHomeDirectory` would resolve
    /// to the extension's CONTAINER, not the home the app writes to. `getpwuid`
    /// returns the user's REAL home even inside the sandbox; a temporary-exception
    /// file entitlement (see VoiceWidget.entitlements) grants access to this path.
    /// In the non-sandboxed app the real home is the same, so both sides agree.
    public static var directory: URL {
        directory(environment: ProcessInfo.processInfo.environment)
    }

    // Compiled into the app and widget: both must use the same explicit override.
    // An isolated candidate never reads, clears or publishes production IPC.
    static func directory(environment: [String: String]) -> URL {
        if let override = environment["VOICEHUB_APP_SUPPORT_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let realHome: String
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            realHome = String(cString: dir)
        } else {
            realHome = NSHomeDirectory()
        }
        let folder = Bundle.main.bundleIdentifier?.contains(".candidate") == true
            ? "VoiceHubCandidate" : "VoiceHub"
        return URL(fileURLWithPath: realHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/\(folder)", isDirectory: true)
    }
    private static var statusFile: URL { directory.appendingPathComponent("status.json") }
    private static var commandFile: URL { directory.appendingPathComponent("command.json") }

    private static func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: - App side (writes status, reads commands)

    public static func publish(status: String, lastText: String) {
        ensureDirectory()
        let snapshot = VoiceWidgetStatus(
            status: status,
            lastText: String(lastText.prefix(140)),
            updatedAt: Date().timeIntervalSince1970
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: statusFile, options: .atomic)
        }
        reloadWidget()
    }

    /// Path the app polls (by mtime) to notice a widget command.
    public static var commandFilePath: String { commandFile.path }

    public static func readCommandAction() -> String? {
        guard let data = try? Data(contentsOf: commandFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return nil }
        return obj["action"]
    }

    public static func clearCommand() {
        try? FileManager.default.removeItem(at: commandFile)
    }

    // MARK: - Widget side (reads status, writes commands)

    public static func readStatus() -> VoiceWidgetStatus {
        guard let data = try? Data(contentsOf: statusFile),
              let snapshot = try? JSONDecoder().decode(VoiceWidgetStatus.self, from: data)
        else { return .empty }
        return snapshot
    }

    public static func requestToggleDictation() {
        ensureDirectory()
        let cmd = ["action": "toggleDictation", "id": UUID().uuidString]
        if let data = try? JSONSerialization.data(withJSONObject: cmd) {
            try? data.write(to: commandFile, options: .atomic)
        }
    }

    // MARK: - Refresh

    public static func reloadWidget() {
        guard ProcessInfo.processInfo.environment["VOICEHUB_APP_SUPPORT_DIR"] == nil else { return }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        #endif
    }
}

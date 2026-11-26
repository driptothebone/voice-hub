#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// `~/.local/bin/voice-hub`, a symlink to the `voice-hub` tool inside the app
/// (`Voice Hub.app/Contents/MacOS/voice-hub`) (#101: the command is on by
/// default). The app makes it by itself at launch; Settings → Agents and
/// `voice-hub cli status|install|remove` show it, remove it and put it back.
///
/// Rules, shared by the app and the command (Foundation only, so the tests
/// run on Linux with a temporary home folder):
///
/// - The link is made only where nothing exists, or replaced only when it is
///   already Voice Hub's: a symlink to this copy's tool, or to the tool of an
///   app whose Info.plist says it is Voice Hub (`isVoiceHubApp`). The path
///   shape or an app's name alone proves nothing. A file, a folder, or a link
///   to anything else (a look-alike app with another bundle identifier, or a
///   dangling link into a bundle that is gone, whose identity cannot be read)
///   is someone else's and is never replaced, removed or followed.
/// - Launch never replaces a working link into another copy of Voice Hub; it
///   replaces one only when that copy's tool is gone. Install (a request)
///   replaces it.
/// - A removal by the user is remembered (a marker file), so later launches
///   leave the link removed until the user installs it again.
/// - Nothing here can fail the app's launch: `ensureAtLaunch` returns a value.
/// - On Linux the command is installed with the server (linux/install.sh);
///   there is no app bundle and nothing to link.
public struct CommandLineToolLink: Sendable {
    public enum State: Equatable, Sendable {
        /// A symlink to this copy's tool.
        case linked
        /// Nothing at the path.
        case missing
        /// A symlink into another Voice Hub app; `present` is false when that
        /// copy's tool is gone.
        case otherCopy(target: String, present: Bool)
        /// A file, a folder, or a symlink to something that is not provably
        /// Voice Hub's (including a dangling link into an app that is gone).
        case foreign

        public var isVoiceHubs: Bool {
            switch self {
            case .linked, .otherCopy: return true
            case .missing, .foreign: return false
            }
        }

        /// The stable word in `voice-hub cli status --json`.
        public var code: String {
            switch self {
            case .linked: return "linked"
            case .missing: return "missing"
            case .otherCopy: return "other_copy"
            case .foreign: return "foreign"
            }
        }
    }

    /// What `ensureAtLaunch` did.
    public enum LaunchOutcome: Equatable, Sendable {
        case linked
        case alreadyLinked
        /// The user removed the link; it stays removed.
        case keptRemoved
        /// This copy has no bundled tool (a development build): nothing to link.
        case noTool
        /// Someone else's file, or a working link into another copy: left alone.
        case leftAlone(State)
        case failed(String)

        /// One line for the diagnostic log (never a secret; paths are the user's own).
        public var logText: String {
            switch self {
            case .linked: return "linked"
            case .alreadyLinked: return "already linked"
            case .keptRemoved: return "kept removed (the user removed it)"
            case .noTool: return "no bundled tool in this build"
            case .leftAlone(let state): return "left alone (\(state.code))"
            case .failed(let message): return "failed: \(message)"
            }
        }
    }

    public struct Failure: Error, Equatable {
        public enum Kind: Equatable, Sendable { case foreign, noTool, failed }
        public let kind: Kind
        public let message: String
    }

    /// Voice Hub's bundle identifier (Info-Voice.plist) and its test copies'.
    public static let bundleIdentifier = "com.driptothebone.voicehub"
    public static let candidateBundleIdentifier = "com.driptothebone.voicehub.candidate"
    /// Where the link lives, relative to the home folder.
    public static let linkRelativePath = ".local/bin/voice-hub"
    /// How messages name it.
    public static let displayPath = "~/.local/bin/voice-hub"
    /// The removal marker, relative to the home folder.
    public static let removedMarkerRelativePath = ".config/voice-hub/cli-link-removed"

    public let home: String
    public let linkPath: String
    /// This copy's bundled tool, or nil for a copy with none (a development
    /// or standalone build), which can show the link but not make it.
    public let toolPath: String?
    public let markerPath: String

    public init(home: String, toolPath: String?) {
        self.home = home
        linkPath = (home as NSString).appendingPathComponent(Self.linkRelativePath)
        markerPath = (home as NSString).appendingPathComponent(Self.removedMarkerRelativePath)
        self.toolPath = toolPath.map(Self.standardized)
    }

    public var binDirectory: String { (linkPath as NSString).deletingLastPathComponent }

    /// `<App>.app/Contents/MacOS/voice-hub` for the app at `appPath`.
    public static func toolPath(appPath: String) -> String {
        (appPath as NSString).appendingPathComponent("Contents/MacOS/voice-hub")
    }

    /// The tool a running `voice-hub` stands for: its own executable (links
    /// resolved) when that is `Contents/MacOS/voice-hub` inside a Voice Hub
    /// app; nil otherwise.
    public static func bundledTool(executable: String) -> String? {
        guard let app = enclosingApp(ofTool: standardized(executable)), isVoiceHubApp(app) else { return nil }
        return standardized(executable)
    }

    /// Whether the app may make the link by itself at launch: only the
    /// released app, never a test copy (`.candidate`, another identifier) or
    /// a copy started with its own data folder (`VOICEHUB_APP_SUPPORT_DIR`),
    /// so test runs never touch the user's `~/.local/bin`.
    public static func linksAtLaunch(bundleIdentifier: String?, environment: [String: String]) -> Bool {
        guard bundleIdentifier == Self.bundleIdentifier else { return false }
        if let folder = environment["VOICEHUB_APP_SUPPORT_DIR"], !folder.isEmpty { return false }
        return true
    }

    // MARK: Reading

    /// What is at the link path, read without following it.
    public func state() -> State {
        var info = stat()
        guard lstat(linkPath, &info) == 0 else {
            // ENOTDIR: `~/.local/bin` (or a parent) is a file: nothing is linked,
            // and making the link will fail without touching that file.
            return errno == ENOENT || errno == ENOTDIR ? .missing : .foreign
        }
        guard (info.st_mode & S_IFMT) == S_IFLNK,
              let target = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath) else { return .foreign }
        let resolved = Self.resolve(target, from: binDirectory)
        if let toolPath, resolved == toolPath { return .linked }
        guard let app = Self.enclosingApp(ofTool: resolved), Self.isVoiceHubApp(app) else { return .foreign }
        return .otherCopy(target: target, present: access(resolved, X_OK) == 0)
    }

    public var removedByUser: Bool {
        var info = stat()
        return lstat(markerPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// This copy's tool exists and can run.
    public var toolExists: Bool { toolPath.map { access($0, X_OK) == 0 } ?? false }

    /// The app folder of `<X>.app/Contents/MacOS/voice-hub`, or nil.
    static func enclosingApp(ofTool path: String) -> String? {
        let parts = (path as NSString).pathComponents
        guard parts.count >= 5 else { return nil }
        let tail = Array(parts.suffix(4))
        guard tail[0].hasSuffix(".app"), tail[0].count > 4, tail[1] == "Contents", tail[2] == "MacOS",
              tail[3] == "voice-hub" else { return nil }
        return NSString.path(withComponents: Array(parts.dropLast(3)))
    }

    /// Whether the app folder at `path` is Voice Hub. Only an Info.plist can
    /// prove it: the bundle is decided by its CFBundleIdentifier alone (the
    /// released app or a `.candidate` test copy). A plist that cannot be read
    /// as one, a bundle folder without one, and a bundle that is gone (a link
    /// into a moved or deleted app dangles) prove nothing, so they are not
    /// Voice Hub: the folder name is never evidence (`Voice Hub (1).app` can
    /// be anyone's), and such a link is left alone.
    public static func isVoiceHubApp(_ path: String) -> Bool {
        let plist = (path as NSString).appendingPathComponent("Contents/Info.plist")
        var info = stat()
        guard lstat(plist, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: URL(fileURLWithPath: plist)),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any],
              let identifier = dictionary["CFBundleIdentifier"] as? String else { return false }
        return identifier == bundleIdentifier || identifier == candidateBundleIdentifier
    }

    static func resolve(_ target: String, from directory: String) -> String {
        standardized(target.hasPrefix("/") ? target : (directory as NSString).appendingPathComponent(target))
    }

    /// Lexical clean-up only (`.`, `..`, double slashes); never follows links.
    public static func standardized(_ path: String) -> String {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(part))
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    // MARK: Changes

    /// At launch: link when the path is free, or when it holds a link into
    /// another Voice Hub whose tool is gone. Never when the user removed it,
    /// never over someone else's file. Never throws.
    @discardableResult
    public func ensureAtLaunch() -> LaunchOutcome {
        guard toolExists else { return .noTool }
        if removedByUser { return .keptRemoved }
        let current = state()
        switch current {
        case .linked:
            return .alreadyLinked
        case .missing:
            break
        case .otherCopy(_, let present):
            guard !present else { return .leftAlone(current) }
        case .foreign:
            return .leftAlone(current)
        }
        do {
            try link(replacing: current)
            return .linked
        } catch let failure as Failure {
            return failure.kind == .foreign ? .leftAlone(.foreign) : .failed(failure.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Settings → Install and `voice-hub cli install`: link this copy,
    /// replacing a link into any Voice Hub app, and forget a removal.
    @discardableResult
    public func install() throws -> State {
        guard toolExists else {
            throw Failure(kind: .noTool, message: "Only the voice-hub inside Voice Hub.app can be linked; this copy is not (a development build?).")
        }
        let current = state()
        switch current {
        case .linked: break
        case .missing, .otherCopy: try link(replacing: current)
        case .foreign: throw foreign()
        }
        try setRemovedByUser(false)
        return state()
    }

    /// Settings → Remove and `voice-hub cli remove`: remove a link into a
    /// Voice Hub app (this copy's or another's) and remember that, so
    /// launches leave it removed. Someone else's file is never removed.
    @discardableResult
    public func remove() throws -> State {
        // A marker path that cannot hold the choice fails before the link goes.
        var info = stat()
        if lstat(markerPath, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG {
            throw Failure(kind: .failed, message: "\(markerPath) exists and is not a regular file, so the removal could not be remembered. Nothing was changed.")
        }
        let current = state()
        switch current {
        case .linked, .otherCopy:
            // Re-check right before: never unlink a file that appeared meanwhile.
            guard state() == current else { throw foreign() }
            guard unlink(linkPath) == 0 || errno == ENOENT else {
                throw Failure(kind: .failed, message: "Could not remove \(linkPath): \(String(cString: strerror(errno))).")
            }
        case .missing: break
        case .foreign: throw foreign()
        }
        try setRemovedByUser(true)
        return state()
    }

    private func foreign() -> Failure {
        Failure(kind: .foreign, message: "\(linkPath) is not Voice Hub's link (a file, a folder or a link to something else). It was left alone; move it away first if you want Voice Hub's command there.")
    }

    /// Creates `~/.local/bin` if needed, then the link. A free path uses
    /// symlink(2), which fails rather than replace anything that appeared
    /// meanwhile; a Voice Hub link is replaced in one rename(2) after a last check.
    private func link(replacing current: State) throws {
        guard let toolPath, toolExists else {
            throw Failure(kind: .noTool, message: "This copy has no bundled voice-hub tool to link.")
        }
        try makeBinDirectory()
        if current == .missing {
            guard symlink(toolPath, linkPath) == 0 else {
                if errno == EEXIST { throw foreign() }
                throw Failure(kind: .failed, message: "Could not create \(linkPath): \(String(cString: strerror(errno))).")
            }
            return
        }
        let temporary = (binDirectory as NSString).appendingPathComponent(".voice-hub.\(getpid()).\(UUID().uuidString).tmp")
        guard symlink(toolPath, temporary) == 0 else {
            throw Failure(kind: .failed, message: "Could not create a link in \(binDirectory): \(String(cString: strerror(errno))).")
        }
        let now = state()
        guard now.isVoiceHubs || now == .missing else {
            unlink(temporary)
            throw foreign()
        }
        guard rename(temporary, linkPath) == 0 else {
            let error = errno
            unlink(temporary)
            throw Failure(kind: .failed, message: "Could not replace \(linkPath): \(String(cString: strerror(error))).")
        }
    }

    private func makeBinDirectory() throws {
        var info = stat()
        if stat(binDirectory, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw Failure(kind: .failed, message: "\(binDirectory) exists and is not a folder.")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: binDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        } catch {
            throw Failure(kind: .failed, message: "Could not create \(binDirectory): \(error.localizedDescription)")
        }
    }

    /// Writes or clears the removal marker (0600 in a 0700 folder). Never
    /// follows a link at the marker's path and never removes anything but a
    /// plain file there.
    func setRemovedByUser(_ removed: Bool) throws {
        var info = stat()
        let exists = lstat(markerPath, &info) == 0
        if !removed {
            guard exists else { return }
            guard (info.st_mode & S_IFMT) == S_IFREG, unlink(markerPath) == 0 || errno == ENOENT else {
                throw Failure(kind: .failed, message: "Could not clear \(markerPath).")
            }
            return
        }
        if exists {
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw Failure(kind: .failed, message: "\(markerPath) exists and is not a regular file.")
            }
            return
        }
        let folder = (markerPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure(kind: .failed, message: "Could not create \(folder): \(error.localizedDescription)")
        }
        let fd = open(markerPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 || errno == EEXIST else {
            throw Failure(kind: .failed, message: "Could not write \(markerPath): \(String(cString: strerror(errno))).")
        }
        if fd >= 0 { close(fd) }
    }

    // MARK: PATH and report

    /// Whether `~/.local/bin` is one of the folders in a `PATH` value; nil
    /// when the PATH is unknown.
    public func isOnPath(_ path: String?) -> Bool? {
        guard let path else { return nil }
        let wanted = Self.standardized(binDirectory)
        return path.split(separator: ":").contains { entry in
            var text = String(entry)
            if text == "~" || text.hasPrefix("~/") { text = home + text.dropFirst() }
            guard text.hasPrefix("/") else { return false }
            return Self.standardized(text) == wanted
        }
    }

    /// `voice-hub cli status|install|remove`: one description of the link.
    /// `target` is shown only for a Voice Hub link, never for someone else's.
    public func report(state: State, onPath: Bool?) -> JSONValue {
        var target: JSONValue = .null
        var present: JSONValue = .null
        if case .otherCopy(let value, let isPresent) = state {
            target = .string(value)
            present = .bool(isPresent)
        } else if state == .linked, let toolPath {
            target = .string(toolPath)
            present = .bool(true)
        }
        return [
            "link": .string(linkPath),
            "state": .string(state.code),
            "target": target,
            "target_present": present,
            "tool": toolExists ? .optional(toolPath) : .null,
            "removed_by_user": .bool(removedByUser),
            "on_path": onPath.map(JSONValue.bool) ?? .null,
        ]
    }
}

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import VoiceHubControl

/// Everything the command needs from the machine, so tests never launch a
/// process, sleep, or touch real files.
public protocol CLISystem: AnyObject {
    var homeDirectory: String { get }
    /// The running command's own executable, symlinks resolved.
    var executablePath: String? { get }
    var timeZone: TimeZone { get }
    func now() -> Date
    func sleep(_ seconds: TimeInterval)
    func fileExists(_ path: String) -> Bool
    func readFile(_ path: String) throws -> Data
    func fileSize(_ path: String) -> Int?
    func writeFile(_ data: Data, to path: String) throws
    func removeFile(_ path: String)
    /// Makes a new, empty file only this user can read (mode 600), for a
    /// secret (#101), and keeps it open: the returned output is bound to the
    /// file it created. Fails when anything already exists at `path`; never
    /// follows a link.
    func createPrivateOutput(_ path: String) throws -> CLIPrivateOutput
    func temporaryFilePath(extension: String) -> String
    /// Runs a program, waits for it, and returns its exit status.
    func run(_ executable: String, _ arguments: [String]) throws -> Int32
}

public final class LiveSystem: CLISystem {
    public init() {}

    public var homeDirectory: String { ControlEndpoint.homeDirectory(fallback: NSHomeDirectory) }

    public var executablePath: String? {
        #if os(Linux)
        guard let resolved = realpath("/proc/self/exe", nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
        #else
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let path = String(cString: buffer)
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
        #endif
    }

    public var timeZone: TimeZone { .current }
    public func now() -> Date { Date() }
    public func sleep(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
    public func fileExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
    public func readFile(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

    public func fileSize(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
    }

    public func writeFile(_ data: Data, to path: String) throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    public func removeFile(_ path: String) { try? FileManager.default.removeItem(atPath: path) }

    public func createPrivateOutput(_ path: String) throws -> CLIPrivateOutput {
        try LivePrivateOutput(path: path)
    }

    public func temporaryFilePath(extension ext: String) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("voice-hub-\(UUID().uuidString).\(ext)").path
    }

    public func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

// File-scope wrappers: inside LivePrivateOutput, `close` and `write` mean its own methods.
private func closeDescriptor(_ descriptor: Int32) { _ = close(descriptor) }
private func writeDescriptor(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, bytes, count)
}

/// A new private file for a secret (#101), bound to the file that was made.
public protocol CLIPrivateOutput: AnyObject {
    /// Writes `data` through the descriptor that made the file, after
    /// checking that the path still names that file and that it is still
    /// private, and checks that again afterwards. Throws when it is not.
    func write(_ data: Data) throws
    /// Finishes a successful write.
    func close()
    /// Gives up: empties the file this output made and removes it, but only
    /// when the path still names that file. Anything else that is at the
    /// path now (someone else's file, a link) is never opened, emptied or
    /// removed.
    func discard()
}

/// `O_CREAT|O_EXCL`, mode 600. The descriptor that made the file is kept
/// until the end: the data goes through it (never through a second `open` of
/// the path, and never with `O_TRUNC`), and its device and inode number say
/// whether the path still refers to the file this output made.
public final class LivePrivateOutput: CLIPrivateOutput {
    private var fd: Int32
    private let path: String
    private let device: dev_t
    private let inode: ino_t

    public init(path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ControlError(.failed, String(cString: strerror(errno))) }
        var info = stat()
        // The mode is exact whatever the umask.
        guard fchmod(descriptor, 0o600) == 0, fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else {
            let error = errno
            closeDescriptor(descriptor)
            throw ControlError(.failed, String(cString: strerror(error)))
        }
        fd = descriptor
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }

    deinit { close() }

    /// The path still names the file this output made (not a replacement,
    /// not a link to something else).
    private var pathIsOurs: Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_dev == device && info.st_ino == inode
    }

    /// Our file is still plain, private and linked only at the path.
    private var fileIsPrivate: Bool {
        var info = stat()
        return fd >= 0 && fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_uid == geteuid() && (info.st_mode & 0o077) == 0 && info.st_nlink == 1
    }

    public func write(_ data: Data) throws {
        guard fileIsPrivate, pathIsOurs else { throw ControlError(.failed, "it is no longer the file voice-hub made") }
        let descriptor = fd
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = writeDescriptor(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ControlError(.failed, String(cString: strerror(errno)))
                }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else { throw ControlError(.failed, String(cString: strerror(errno))) }
        guard fileIsPrivate, pathIsOurs else { throw ControlError(.failed, "it was replaced while voice-hub wrote it") }
    }

    public func close() {
        guard fd >= 0 else { return }
        closeDescriptor(fd)
        fd = -1
    }

    public func discard() {
        // Our own file: empty it so a secret is not left behind, whatever
        // happened to its name.
        if fd >= 0 { _ = ftruncate(fd, 0) }
        if pathIsOurs { _ = unlink(path) }
        close()
    }
}

/// The Voice Hub.app this command lives in, when it runs from
/// `Voice Hub.app/Contents/MacOS/voice-hub` (directly or through a symlink).
public struct EnclosingApp: Equatable {
    public let path: String
    public let bundleIdentifier: String?
    public let version: String?

    /// `/A/Voice Hub.app/Contents/MacOS/voice-hub` → `/A/Voice Hub.app`.
    public static func appPath(containing executable: String) -> String? {
        let parts = executable.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 4, parts[parts.count - 2] == "MacOS", parts[parts.count - 3] == "Contents",
              parts[parts.count - 4].hasSuffix(".app") else { return nil }
        return "/" + parts[..<(parts.count - 3)].joined(separator: "/")
    }

    static func find(system: CLISystem) -> EnclosingApp? {
        guard let executable = system.executablePath, let app = appPath(containing: executable) else { return nil }
        let plist = infoPlist(appPath: app, system: system)
        return EnclosingApp(path: app, bundleIdentifier: plist?["CFBundleIdentifier"] as? String,
                            version: plist?["CFBundleShortVersionString"] as? String)
    }

    /// The CFBundleIdentifier of the app at `appPath`, or nil when its
    /// Info.plist cannot be read.
    static func bundleIdentifier(appPath: String, system: CLISystem) -> String? {
        infoPlist(appPath: appPath, system: system)?["CFBundleIdentifier"] as? String
    }

    static func infoPlist(appPath: String, system: CLISystem) -> [String: Any]? {
        (try? system.readFile(appPath + "/Contents/Info.plist"))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }
}

/// Defaults that follow the app the command works with.
enum CLIDefaults {
    /// The app's default HTTP API port, as the app's `Paths.serverPort`
    /// computes it: 18788 for a `.candidate` test copy, so its command never
    /// falls back to the installed app's 8788; otherwise 8788.
    static func serverPort(bundleIdentifier: String?) -> Int {
        bundleIdentifier?.hasSuffix(".candidate") == true ? 18788 : 8788
    }
}

/// How `voice-hub app launch` finds and opens the app.
public enum AppLauncher {
    public enum Target: Equatable {
        case path(String)
        case bundleIdentifier(String)
    }

    /// The bundle id of public builds, used when nothing better is known.
    public static let defaultBundleIdentifier = "com.driptothebone.voicehub"
    public static let launchTimeout: TimeInterval = 20
    public static let quitTimeout: TimeInterval = 10
    /// Secrets are kept off `open`'s command line, where other processes could
    /// see them: the client-side keys, and the app's development key override
    /// (an app started this way uses its saved keys instead).
    static let privateVariables: Set<String> = ["VOICEHUB_API_KEY", "VOICEHUB_TOKEN", "VOICEHUB_SERVER_TOKEN"]

    /// `VOICEHUB_APP_PATH` > the app containing this command > `open -b`.
    public static func target(environment: [String: String], enclosing: EnclosingApp?) -> Target {
        if let path = environment["VOICEHUB_APP_PATH"], !path.isEmpty { return .path(path) }
        if let enclosing { return .path(enclosing.path) }
        return .bundleIdentifier(defaultBundleIdentifier)
    }

    /// `/usr/bin/open` arguments: in the background (-g), passing every
    /// VOICEHUB_* variable of this environment with `--env` (see `man open`).
    public static func openArguments(target: Target, environment: [String: String]) -> [String] {
        var arguments = ["-g"]
        for name in environment.keys.sorted() where name.hasPrefix("VOICEHUB_") && !privateVariables.contains(name) {
            arguments += ["--env", "\(name)=\(environment[name] ?? "")"]
        }
        switch target {
        case .path(let path): arguments += ["-a", path]
        case .bundleIdentifier(let identifier): arguments += ["-b", identifier]
        }
        return arguments
    }
}

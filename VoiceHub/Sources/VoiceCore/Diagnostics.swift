import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Private, bounded diagnostics. Document identifiers never belong in messages.
enum Diagnostics {
    /// Keep only presence, never AXDocument (paths/URLs/opaque identifiers) or
    /// window titles. The full fingerprint remains in memory for delivery safety.
    static func dictationTarget(appName: String, pid: pid_t, bundleID: String,
                                windowCaptured: Bool, fingerprint: TargetFingerprint) -> String {
        let window = windowCaptured ? "window-captured" : "no-window"
        let document = fingerprint.document == nil ? "document-absent" : "document-present"
        return "STT target app: \(appName) pid=\(pid) bundle=\(bundleID) \(window) \(document)"
    }

    static let maximumBytes = 1024 * 1024
    private static let lock = NSLock()

    static func log(_ message: String, to path: String) {
        lock.lock(); defer { lock.unlock() }
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().path
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), chmod(directory, 0o700) == 0 else { return }
        // Never follow an existing symlink, including a substituted log file.
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, fchmod(fd, 0o600) == 0 else {
            close(fd); return
        }
        let data = Data("\(Date()): \(message.prefix(8192))\n".utf8)
        if Int64(info.st_size) + Int64(data.count) > maximumBytes {
            close(fd)
            let previous = path + ".1"
            // rename replaces the directory entry without following symlinks.
            guard rename(path, previous) == 0 else { return }
            let next = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard next >= 0 else { return }
            let handle = FileHandle(fileDescriptor: next, closeOnDealloc: true)
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }
}

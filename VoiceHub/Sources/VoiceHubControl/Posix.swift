#if canImport(Darwin)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The few POSIX calls whose spelling differs between macOS (Darwin) and
/// Linux (Glibc). Everything else in the control channel is plain POSIX.
enum Posix {
    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }

    /// send() that never raises SIGPIPE. Darwin uses SO_NOSIGPIPE on the
    /// socket (see SocketIO.prepare); Linux needs MSG_NOSIGNAL per call.
    static func send(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.send(fd, pointer, count, 0)
        #else
        return Glibc.send(fd, pointer, count, Int32(MSG_NOSIGNAL))
        #endif
    }

    static var streamType: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    /// The connecting process's user id: getpeereid on macOS, SO_PEERCRED on
    /// Linux. Nil when the kernel cannot tell us (the caller refuses).
    static func peerUID(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
        #else
        // struct ucred { pid_t pid; uid_t uid; gid_t gid; } — Glibc hides the
        // named type behind _GNU_SOURCE, so read the same layout directly.
        var cred: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout.size(ofValue: cred))
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) == 0,
              length == socklen_t(MemoryLayout.size(ofValue: cred)) else { return nil }
        return uid_t(cred.uid)
        #endif
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Who this Voice Hub server is (issue #80): the name it reports as `name` in
/// `GET /health`, so a client that adds it gets a useful default name without
/// typing one, and its server ID, so a client can tell that an address leads
/// to the server it paired with. Foundation only: the Mac app and the Linux
/// server report both the same way.
enum ServerIdentity {
    static let maximumLength = 64

    /// `<appSupport>/server-id`: one random UUID, made at first start, 0600.
    static let idFileName = "server-id"

    /// `platform` in `/health`, `/server/info` and `network status`.
    static var platform: String {
        #if os(macOS)
        return "macos"
        #elseif os(Linux)
        return "linux"
        #else
        return "unknown"
        #endif
    }

    /// This server's ID, read (or made) once per launch. It never changes:
    /// not on rename, not on a new address, not on restart. nil only when the
    /// file can't be read or made; `/health` then reports no `id`.
    static let currentID: String? = loadOrCreateID(
        directory: Paths.appSupportDir, log: { Diagnostics.log($0, to: Paths.diagnosticLog) })

    /// Reads `<directory>/server-id`, or makes it when it does not exist yet.
    ///
    /// - An existing file must hold exactly one UUID (whitespace around it is
    ///   allowed). It is never rewritten, so the ID stays what clients bound.
    /// - A file that holds anything else, a symlink or a non-regular file is
    ///   left exactly as it is and no ID is reported (nil, logged): making a
    ///   new one would make every paired client see "a different device".
    /// - A missing file is made with a fresh lowercase UUID, written in full
    ///   to a 0600 temporary file and then hard-linked into place, so two
    ///   processes starting at once agree on one ID and no reader ever sees a
    ///   partial file.
    static func loadOrCreateID(directory: String, log: (String) -> Void = { _ in },
                               makeID: () -> String = { UUID().uuidString.lowercased() }) -> String? {
        let path = (directory as NSString).appendingPathComponent(idFileName)
        for _ in 0..<2 {
            switch readID(at: path) {
            case .found(let id): return id
            case .unusable(let why):
                log("Server ID: \(idFileName) \(why); left as it is, so this server reports no ID")
                return nil
            case .missing:
                switch createID(at: path, directory: directory, id: makeID()) {
                case .created(let id): return id
                case .exists: continue   // another process made it first: read theirs
                case .failed(let why):
                    log("Server ID: could not make \(idFileName): \(why); this server reports no ID")
                    return nil
                }
            }
        }
        log("Server ID: \(idFileName) appeared and went away while starting; this server reports no ID")
        return nil
    }

    private enum ReadOutcome { case found(String), missing, unusable(String) }

    private static func readID(at path: String) -> ReadOutcome {
        var info = stat()
        if lstat(path, &info) != 0 {
            return errno == ENOENT ? .missing : .unusable("can't be read (\(String(cString: strerror(errno))))")
        }
        guard Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG) else { return .unusable("is not a regular file") }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unusable("can't be read (\(String(cString: strerror(errno))))") }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 256)
        var count = 0
        while count < buffer.count {
            let got = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + count, $0.count - count) }
            if got < 0 { if errno == EINTR { continue }; return .unusable("can't be read") }
            if got == 0 { break }
            count += got
        }
        guard count < buffer.count,
              let text = String(bytes: buffer[0..<count], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let uuid = UUID(uuidString: text) else {
            return .unusable("does not hold a server ID")
        }
        // Keep it private even if something loosened it. Never rewritten.
        if Int(info.st_mode) & 0o777 != 0o600 { _ = fchmod(fd, 0o600) }
        return .found(uuid.uuidString.lowercased())
    }

    private enum CreateOutcome { case created(String), exists, failed(String) }

    private static func createID(at path: String, directory: String, id: String) -> CreateOutcome {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            return .failed("no data folder (\(error.localizedDescription))")
        }
        let temporary = (directory as NSString).appendingPathComponent(".\(idFileName).\(UUID().uuidString).tmp")
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed(String(cString: strerror(errno))) }
        defer { unlink(temporary) }
        let bytes = Array((id + "\n").utf8)
        var written = 0
        var failure: Int32 = fchmod(fd, 0o600) == 0 ? 0 : errno
        while failure == 0, written < bytes.count {
            let wrote = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + written, $0.count - written) }
            if wrote < 0 { if errno != EINTR { failure = errno } } else { written += wrote }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure != 0 { return .failed(String(cString: strerror(failure))) }
        // link(2) never replaces an existing file: the first process wins.
        if link(temporary, path) != 0 {
            return errno == EEXIST ? .exists : .failed(String(cString: strerror(errno)))
        }
        return .created(id)
    }

    /// `VOICEHUB_SERVER_NAME` when set, else this machine's host name without
    /// its domain (`studio.local` → `studio`). nil when neither gives a name.
    static func name(environment: [String: String] = ProcessInfo.processInfo.environment,
                     hostName: () -> String? = systemHostName) -> String? {
        if let configured = environment["VOICEHUB_SERVER_NAME"].flatMap(clean) { return configured }
        guard let host = hostName() else { return nil }
        let short = host.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? host
        return clean(short)
    }

    /// Read once: the host name does not change while the server runs.
    static let current: String? = name()

    /// `gethostname`, which never blocks on the network (unlike some host
    /// name lookups on macOS).
    static func systemHostName() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// Printable text without control characters or line breaks, spaces
    /// collapsed, at most `maximumLength` characters; nil when nothing is left.
    static func clean(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars.map { scalar -> Unicode.Scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) ? " " : scalar
        }
        var text = String(String.UnicodeScalarView(scalars))
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.count > maximumLength {
            text = String(text.prefix(maximumLength)).trimmingCharacters(in: .whitespaces)
        }
        return text.isEmpty ? nil : text
    }
}

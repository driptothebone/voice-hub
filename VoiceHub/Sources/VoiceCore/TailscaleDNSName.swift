import Foundation

/// This machine's MagicDNS name (issue #80), for `/server/info` and
/// `network status` (`tailscale.dns_name`). It comes from
/// `tailscale status --json` when the `tailscale` command is there and
/// reports one; otherwise it is absent. A client never sends the name in
/// `Host` (the server refuses DNS names there): it only finds the server's
/// Tailscale address again if that address changes. Foundation only.
final class TailscaleDNSName {
    /// The `tailscale` command must answer within this, or the name is absent.
    static let lookupTimeoutSeconds: TimeInterval = 2
    /// How long one answer (a name or none) is reused.
    static let cacheSeconds: TimeInterval = 60
    /// `tailscale status --json` lists every peer; more than this is not it.
    static let maximumOutputBytes = 8 * 1024 * 1024

    static let shared = TailscaleDNSName()

    private let lookup: () -> String?
    private let lock = NSLock()
    private let lookupLock = NSLock()
    private var cached: (value: String?, at: Date)?

    /// `lookup` is a test seam; the default runs the `tailscale` command.
    init(lookup: @escaping () -> String? = { TailscaleDNSName.runLookup() }) {
        self.lookup = lookup
    }

    /// The name, looking it up when the last answer is older than
    /// `cacheSeconds`. May block up to `worstCaseSeconds`: never call it
    /// on the main queue or the listener's accept queue.
    func current(now: Date = Date()) -> String? {
        if let fresh = cachedAnswer(now: now) { return fresh.value }
        lookupLock.lock()
        defer { lookupLock.unlock() }
        // Another caller may have looked it up while this one waited.
        if let fresh = cachedAnswer(now: now) { return fresh.value }
        let value = lookup()
        lock.lock()
        cached = (value, now)
        lock.unlock()
        return value
    }

    /// The last answer, without ever running the command (nil when none yet).
    /// For JSON built on the main queue (`status`, `doctor`).
    var lastKnown: String? {
        lock.lock(); defer { lock.unlock() }
        return cached?.value ?? nil
    }

    private func cachedAnswer(now: Date) -> (value: String?, at: Date)? {
        lock.lock(); defer { lock.unlock() }
        guard let cached, now.timeIntervalSince(cached.at) >= 0,
              now.timeIntervalSince(cached.at) < Self.cacheSeconds else { return nil }
        return cached
    }

    // MARK: - The command

    /// `VOICEHUB_TAILSCALE`, then PATH, then the usual install places.
    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let fm = FileManager.default
        if let override = environment["VOICEHUB_TAILSCALE"], !override.isEmpty {
            return fm.isExecutableFile(atPath: override) ? override : nil
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = String(directory) + "/tailscale"
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        #if os(macOS)
        // The Mac app's own copy of the command line tool, then Homebrew.
        let fallbacks = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                         "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        #else
        let fallbacks = ["/usr/bin/tailscale", "/usr/local/bin/tailscale", "/usr/sbin/tailscale"]
        #endif
        return fallbacks.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Runs `tailscale status --json`, bounded by `lookupTimeoutSeconds` and
    /// `maximumOutputBytes`. nil when the command is missing, fails, hangs or
    /// reports no MagicDNS name. Never returns later than `worstCaseSeconds`
    /// (with the default timeout): a command that ignores TERM is killed and
    /// reaped.
    static func runLookup(executable path: String? = executable(),
                          timeout: TimeInterval = lookupTimeoutSeconds) -> String? {
        guard let path,
              let result = capture(executable: path, arguments: ["status", "--json"],
                                   timeout: timeout),
              result.exitedCleanly, !result.overflowed else { return nil }
        return dnsName(fromStatusJSON: result.data)
    }

    /// After `timeout`: TERM, `terminateGraceSeconds` later KILL, then up to
    /// `killWaitSeconds` for the exit to be reaped and `readerJoinSeconds`
    /// for the output reader to stop: 2 + 0.4 + 0.4 + 0.2 = 3 s in all.
    static let terminateGraceSeconds: TimeInterval = 0.4
    static let killWaitSeconds: TimeInterval = 0.4
    static let readerJoinSeconds: TimeInterval = 0.2
    static var worstCaseSeconds: TimeInterval {
        lookupTimeoutSeconds + terminateGraceSeconds + killWaitSeconds + readerJoinSeconds
    }

    /// What one bounded run of a command left behind (also the test seam).
    struct Capture {
        var data: Data
        var overflowed: Bool
        /// Exit reason `.exit` with status 0, in time, with the output fully read.
        var exitedCleanly: Bool
        var timedOut: Bool
        var processIdentifier: Int32
        /// The command was reaped (not running) when `capture` returned.
        var childReaped: Bool
        /// The output reader had stopped (so no read is blocked on the pipe).
        var readerFinished: Bool
    }

    /// Runs a command to completion within `timeout`, collecting at most
    /// `maximumBytes` of its output. On timeout the command gets TERM, then
    /// KILL, and is reaped. The reader polls with a short interval and a
    /// cancel flag instead of blocking on the pipe, so it always ends (even
    /// when a grandchild keeps the pipe open), and it alone uses the read
    /// end: nothing closes a descriptor another thread is reading.
    /// nil when the command cannot be started.
    static func capture(executable path: String, arguments: [String],
                        timeout: TimeInterval,
                        maximumBytes: Int = maximumOutputBytes,
                        terminateGrace: TimeInterval = terminateGraceSeconds,
                        killWait: TimeInterval = killWaitSeconds,
                        readerJoin: TimeInterval = readerJoinSeconds) -> Capture? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            #if os(Linux)
            try ProcessLaunch.run(process)
            #else
            try process.run()
            #endif
        } catch {
            return nil
        }
        // Read on another thread so a large answer never fills the pipe and
        // stalls the command; stop reading past the size limit. The closure
        // keeps `output` (and so the descriptor) alive until the loop ends.
        let collected = DispatchSemaphore(value: 0)
        let box = OutputBox()
        DispatchQueue.global(qos: .utility).async {
            let descriptor = output.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while !box.cancelled {
                var watch = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&watch, 1, 25)
                if ready < 0 { if errno == EINTR { continue } else { break } }
                if ready == 0 { continue }
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    if !box.append(Data(buffer[0..<count]), limit: maximumBytes) { break }
                } else if count == 0 {
                    break
                } else if errno != EINTR && errno != EAGAIN {
                    break
                }
            }
            // The only reader is done: close the read end here, never from
            // another thread while a read could still be using it.
            try? output.fileHandleForReading.close()
            collected.signal()
        }
        var timedOut = false
        var readerFinished = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + terminateGrace) == .timedOut {
                // TERM was ignored: KILL cannot be. Only while the exit has
                // not been reaped, so the pid cannot belong to anyone else.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = exited.wait(timeout: .now() + killWait)
            }
            box.cancel()
            readerFinished = collected.wait(timeout: .now() + readerJoin) == .success
        } else {
            // The command has exited; its output ends once the pipe drains.
            readerFinished = collected.wait(timeout: .now() + 1) == .success
            if !readerFinished {
                box.cancel()
                readerFinished = collected.wait(timeout: .now() + readerJoin) == .success
            }
        }
        let reaped = !process.isRunning
        let clean = !timedOut && readerFinished && reaped
            && process.terminationReason == .exit && process.terminationStatus == 0
        return Capture(data: box.data, overflowed: box.overflowed, exitedCleanly: clean,
                       timedOut: timedOut, processIdentifier: process.processIdentifier,
                       childReaped: reaped, readerFinished: readerFinished)
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storedData = Data()
        private var storedOverflowed = false
        private var storedCancelled = false

        var data: Data { lock.lock(); defer { lock.unlock() }; return storedData }
        var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return storedOverflowed }
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return storedCancelled }
        func cancel() { lock.lock(); storedCancelled = true; lock.unlock() }

        func append(_ chunk: Data, limit: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard storedData.count + chunk.count <= limit else { storedOverflowed = true; return false }
            storedData.append(chunk)
            return true
        }
    }

    // MARK: - Pure part (tested)

    /// `Self.DNSName` from `tailscale status --json`, without its final dot
    /// and lowercased. nil unless the backend is running (when it says), the
    /// tailnet has MagicDNS on (when it says) and the name is a plain DNS name.
    static func dnsName(fromStatusJSON data: Data) -> String? {
        guard let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let me = status["Self"] as? [String: Any],
              let raw = me["DNSName"] as? String else { return nil }
        if let state = status["BackendState"] as? String, state != "Running" { return nil }
        if let tailnet = status["CurrentTailnet"] as? [String: Any],
           let magicDNS = tailnet["MagicDNSEnabled"] as? Bool, !magicDNS { return nil }
        var name = raw.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        return validDNSName(name) ? name : nil
    }

    /// Letters, digits and hyphens in dot-separated labels of 1–63
    /// characters, at least two labels, at most 253 characters.
    static func validDNSName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
            return label.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
        }
    }
}

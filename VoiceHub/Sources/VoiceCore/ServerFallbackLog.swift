import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Speech servers (issues #52, #80): a small local counter of how often this
// Mac's models stood in for the speech servers, and of what each server did.
// The goal is 0%: `fallbacks / routed`. The UI reads `snapshot()`; nothing
// here ever holds a key, audio, text or server text, only reason codes
// (`SpeechServerError.reason`) and the servers' ids and names.

/// One request that was meant for the servers and was done on this Mac.
struct ServerFallbackEvent: Codable, Equatable {
    enum Direction: String, Codable, Equatable {
        /// The only direction today: no server could, this Mac did.
        case serverToThisMac = "server_to_this_mac"
    }

    let time: Date
    let direction: Direction
    let kind: ServerSpeechKind
    let source: ServerRequestSource
    /// `SpeechServerError.reason`, e.g. `unreachable`, `timeout`, `unauthorized`.
    let reason: String
    /// false: no server was asked (each was in its cool-down after it was
    /// down or too slow).
    let serverTried: Bool
    /// false: this Mac had no model for it either, so the request failed.
    let localAvailable: Bool
    /// The server whose failure (or skip) `reason` is; nil when the list had
    /// no usable server, and in counts from before the server list.
    var server: SpeechServerRef? = nil

    /// Times are kept to the second: the file stores ISO 8601 without
    /// fractions, so a saved and re-read event equals the original.
    static func timestamp(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}

/// What one server in the list did, by server id.
struct ServerUseCounts: Codable, Equatable {
    /// Its display name at its latest request.
    var name: String
    /// Requests it did.
    var done = 0
    /// Requests it was asked for and could not do (the next server or this
    /// Mac then did them, or they failed).
    var failures = 0
    var failuresByReason: [String: Int] = [:]
}

/// What the UI shows. Counts start at `since` (first use, or the last reset).
struct ServerRoutingCounts: Codable, Equatable {
    static let schema = 2
    /// Most recent fallbacks kept, newest last.
    static let recentLimit = 100

    var schema = ServerRoutingCounts.schema
    var since: Date
    /// Requests meant for the servers (done on one or fallen back), not cancelled ones.
    var routed = 0
    /// Requests a server did (any of them).
    var doneOnServer = 0
    var fallbacks = 0
    var fallbacksByReason: [String: Int] = [:]
    var recent: [ServerFallbackEvent] = []
    /// Per server, by id.
    var servers: [String: ServerUseCounts] = [:]
    /// The server that did the latest request a server did.
    var lastServer: SpeechServerRef? = nil

    init(since: Date) { self.since = since }

    /// 0...1, or nil before the first request.
    var fallbackRate: Double? { routed > 0 ? Double(fallbacks) / Double(routed) : nil }
    var lastFallback: ServerFallbackEvent? { recent.last }
}

extension Notification.Name {
    /// Posted on the main queue after the counts change.
    static let serverRoutingCountsChanged = Notification.Name("VoiceHub.serverRoutingCountsChanged")
}

/// Thread-safe; every change is saved at once (one small file, mode 0600).
final class ServerFallbackLog {
    static let fileName = "speech-routing.json"
    /// The counts of builds before the server list (one fixed server).
    /// Read once into the new file, then removed.
    static let legacyFileName = "gx-routing.json"

    let url: URL
    private let lock = NSLock()
    private var counts: ServerRoutingCounts
    private let now: () -> Date
    private let notify: Bool

    init(url: URL, now: @escaping () -> Date = Date.init, notify: Bool = true) {
        self.url = url
        self.now = now
        self.notify = notify
        if let saved = Self.read(url) {
            counts = saved
        } else {
            let legacy = url.deletingLastPathComponent().appendingPathComponent(Self.legacyFileName)
            if let old = Self.readLegacy(legacy) {
                counts = old
                Self.save(old, to: url)
                unlink(legacy.path)
            } else {
                counts = ServerRoutingCounts(since: ServerFallbackEvent.timestamp(now()))
            }
        }
    }

    func snapshot() -> ServerRoutingCounts {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    func recordServer(_ server: SpeechServerRef, kind: ServerSpeechKind) {
        update {
            $0.routed += 1
            $0.doneOnServer += 1
            $0.servers[server.id, default: ServerUseCounts(name: server.name)].done += 1
            $0.servers[server.id]?.name = server.name
            $0.lastServer = server
        }
    }

    /// `server` was asked and could not do it; the request goes on to the
    /// next server or this Mac and is counted there.
    func recordServerFailure(_ server: SpeechServerRef, reason: String) {
        update {
            $0.servers[server.id, default: ServerUseCounts(name: server.name)].failures += 1
            $0.servers[server.id]?.failuresByReason[reason, default: 0] += 1
            $0.servers[server.id]?.name = server.name
        }
    }

    func recordFallback(_ event: ServerFallbackEvent) {
        update {
            $0.routed += 1
            $0.fallbacks += 1
            $0.fallbacksByReason[event.reason, default: 0] += 1
            $0.recent.append(event)
            if $0.recent.count > ServerRoutingCounts.recentLimit {
                $0.recent.removeFirst($0.recent.count - ServerRoutingCounts.recentLimit)
            }
        }
    }

    /// A server was removed from the list: its own counts go too (the
    /// totals and recent fallbacks stay).
    func forget(server id: String) {
        update {
            $0.servers[id] = nil
            if $0.lastServer?.id == id { $0.lastServer = nil }
        }
    }

    /// Starts counting again from now.
    func reset() {
        let since = ServerFallbackEvent.timestamp(now())
        update { $0 = ServerRoutingCounts(since: since) }
    }

    private func update(_ change: (inout ServerRoutingCounts) -> Void) {
        lock.lock()
        change(&counts)
        let copy = counts
        // Saved under the lock so two writers never race the rename.
        Self.save(copy, to: url)
        lock.unlock()
        if notify {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .serverRoutingCountsChanged, object: nil) }
        }
    }

    // MARK: File

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func read(_ url: URL) -> ServerRoutingCounts? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A damaged or newer file starts a fresh count; it is overwritten on
        // the next change (it holds only counts, nothing to recover).
        guard let counts = try? decoder().decode(ServerRoutingCounts.self, from: data),
              counts.schema == ServerRoutingCounts.schema else { return nil }
        return counts
    }

    /// Schema 1 (`gx-routing.json`): the same totals for the one server older
    /// builds had. They carry over; per-server counts start now.
    private struct LegacyCounts: Decodable {
        struct Event: Decodable {
            let time: Date
            let kind: ServerSpeechKind
            let source: ServerRequestSource
            let reason: String
            let gxTried: Bool
            let localAvailable: Bool
        }
        let schema: Int
        let since: Date
        let routed: Int
        let doneOnGX: Int
        let fallbacks: Int
        let fallbacksByReason: [String: Int]
        let recent: [Event]
    }

    private static func readLegacy(_ url: URL) -> ServerRoutingCounts? {
        guard let data = try? Data(contentsOf: url),
              let old = try? decoder().decode(LegacyCounts.self, from: data), old.schema == 1 else { return nil }
        var counts = ServerRoutingCounts(since: old.since)
        counts.routed = old.routed
        counts.doneOnServer = old.doneOnGX
        counts.fallbacks = old.fallbacks
        counts.fallbacksByReason = old.fallbacksByReason
        counts.recent = old.recent.suffix(ServerRoutingCounts.recentLimit).map {
            ServerFallbackEvent(time: $0.time, direction: .serverToThisMac, kind: $0.kind, source: $0.source,
                                reason: $0.reason, serverTried: $0.gxTried, localAvailable: $0.localAvailable)
        }
        return counts
    }

    private static func save(_ counts: ServerRoutingCounts, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(counts) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 { if errno == EINTR { continue }; return false }
                offset += count
            }
            return true
        }
        close(fd)
        if !written || rename(temporary.path, url.path) != 0 { unlink(temporary.path) }
    }
}

#if canImport(Security)
extension ServerFallbackLog {
    static let shared = ServerFallbackLog(url: URL(fileURLWithPath: Paths.appSupportDir).appendingPathComponent(fileName))
}
#endif

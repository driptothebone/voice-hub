import Foundation

/// Local metadata-only JSONL audit trail. Never serialize a Request or headers:
/// route is allowlisted, and unknown paths become /other (no query or text).
/// `keyName` is the name of the API key a request used (never the secret);
/// `auth` says how it was let in or why it was refused (`APIAuthorizer`).
struct ServerAccessEntry: Codable {
    let time: String
    let clientIP: String
    let networkKind: String
    let method: String
    let route: String
    let status: Int
    let durationMS: Int
    var keyName: String?
    var auth: String?

    /// The documented `auth` values; anything else is dropped.
    static let authValues: Set<String> = [
        "open", "local", "control", "key", "missing_key", "invalid_key", "expired_key", "revoked_key",
        "missing_scope", "refused_network", "refused_browser", "refused_host", "no_remote_key",
    ]

    static func route(_ path: String) -> String {
        if ["/health", "/server/info", "/pair", "/stt", "/tts", "/voices", "/jobs", "/v1/models",
            "/v1/audio/transcriptions", "/v1/audio/speech", "/v1/audio/voices",
            "/v1/audio/models"].contains(path) { return path }
        if path.hasPrefix("/jobs/") { return "/jobs/:id" }
        return "/other"
    }

    static func method(_ value: String) -> String {
        ["GET", "POST"].contains(value) ? value : "-"
    }
}

/// Append-only: a request costs one short write, not a read and rewrite of
/// the whole file (that ran ~30 times a minute on the live Mac and made every
/// reader wait). The file is trimmed back to the newest `maximumEntries` only
/// when it grows `trimSlack` lines past that, or past `maximumBytes`. Readers
/// see the newest `maximumEntries` either way.
final class ServerAccessLog {
    static let shared = ServerAccessLog(url: URL(fileURLWithPath: Paths.appSupportDir)
        .appendingPathComponent("server-access.jsonl"))
    static let maximumEntries = 1000
    static let maximumBytes = 1_000_000
    /// Lines allowed past `maximumEntries` before a trim rewrites the file.
    static let trimSlack = 200

    let url: URL
    private let queue = DispatchQueue(label: "voicehub.server.access-log")
    private let encoder = JSONEncoder()
    /// Lines and bytes in the file as of the last write; nil until first
    /// read. Only `queue` writes them; `count()` reads the line count under
    /// `lock` so it never waits behind a write.
    private var lineCount: Int?
    private var byteCount: UInt64?
    private let lock = NSLock()
    private var publishedCount: Int?

    init(url: URL) { self.url = url }

    func record(clientIP: String, kind: ClientNetworkKind?, method: String,
                path: String, status: Int, durationMS: Int,
                keyName: String? = nil, auth: String? = nil) {
        let entry = ServerAccessEntry(time: ISO8601DateFormatter().string(from: Date()),
            clientIP: clientIP, networkKind: kind?.rawValue ?? "unknown",
            method: ServerAccessEntry.method(method), route: ServerAccessEntry.route(path),
            status: status, durationMS: max(0, durationMS),
            keyName: keyName, auth: auth.flatMap { ServerAccessEntry.authValues.contains($0) ? $0 : nil })
        queue.async { [self] in
            guard let line = try? encoder.encode(entry) else { return }
            do {
                try append(line)
            } catch {
                // A logging failure must not break the API response.
            }
        }
    }

    /// The newest `limit` entries, oldest first. Unreadable lines are skipped.
    /// Reads the file: call it off the main thread.
    func entries(limit: Int) -> [ServerAccessEntry] {
        queue.sync {
            guard limit > 0, let data = try? Data(contentsOf: url) else { return [] }
            let decoder = JSONDecoder()
            let lines = data.split(separator: 10)
            return lines.suffix(min(limit, Self.maximumEntries))
                .compactMap { try? decoder.decode(ServerAccessEntry.self, from: Data($0)) }
        }
    }

    /// Entries a reader can see (at most `maximumEntries`). Answered from
    /// memory once the file has been read; never waits behind a write then.
    func count() -> Int {
        lock.lock()
        let known = publishedCount
        lock.unlock()
        if let known { return min(known, Self.maximumEntries) }
        return queue.sync {
            loadCountsIfNeeded()
            return min(lineCount ?? 0, Self.maximumEntries)
        }
    }

    /// Ensure Finder can open an empty log even before the first API request.
    func prepareFile() -> URL {
        queue.sync {
            if !FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try? Data().write(to: url, options: .atomic)
                setCounts(lines: 0, bytes: 0)
            }
            return url
        }
    }

    func flush() { queue.sync {} }

    // MARK: - On `queue`

    private func append(_ line: Data) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            setCounts(lines: 0, bytes: 0)
        }
        let handle = try FileHandle(forUpdating: url)
        let size: UInt64
        let written: Int
        do {
            defer { try? handle.close() }
            size = try handle.seekToEnd()
            // The file changed behind our back (edited, replaced, truncated):
            // count it again rather than trust the remembered numbers.
            if size != byteCount { loadCountsIfNeeded(force: true) }
            var chunk = Data()
            if size > 0 {
                // Never glue a line onto a partial last line.
                try handle.seek(toOffset: size - 1)
                if try handle.read(upToCount: 1) != Data([10]) { chunk.append(10) }
                try handle.seekToEnd()
            }
            chunk.append(line)
            chunk.append(10)
            try handle.write(contentsOf: chunk)
            written = chunk.count
        }
        let lines = (lineCount ?? 0) + 1
        let bytes = size + UInt64(written)
        setCounts(lines: lines, bytes: bytes)
        if lines > Self.maximumEntries + Self.trimSlack || bytes > UInt64(Self.maximumBytes) {
            try trim()
        }
    }

    /// Keep the newest lines within both limits and rewrite the file once.
    private func trim() throws {
        var lines = ((try? Data(contentsOf: url)) ?? Data()).split(separator: 10).map { Data($0) }
        if lines.count > Self.maximumEntries {
            lines.removeFirst(lines.count - Self.maximumEntries)
        }
        var bytes = lines.reduce(0) { $0 + $1.count + 1 }
        while bytes > Self.maximumBytes && lines.count > 1 {
            bytes -= lines.removeFirst().count + 1
        }
        var data = Data(capacity: bytes)
        for line in lines { data.append(line); data.append(10) }
        try data.write(to: url, options: .atomic)
        setCounts(lines: lines.count, bytes: UInt64(data.count))
    }

    private func loadCountsIfNeeded(force: Bool = false) {
        guard force || lineCount == nil else { return }
        guard let data = try? Data(contentsOf: url) else {
            setCounts(lines: 0, bytes: nil)
            return
        }
        var lines = data.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        if let last = data.last, last != 10 { lines += 1 }
        setCounts(lines: lines, bytes: UInt64(data.count))
    }

    private func setCounts(lines: Int, bytes: UInt64?) {
        lineCount = lines
        byteCount = bytes
        lock.lock()
        publishedCount = lines
        lock.unlock()
    }
}

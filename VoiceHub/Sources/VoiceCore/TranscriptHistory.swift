import Foundation

/// One past dictation transcript, kept for the "Recent" history menu.
/// Persisted (last 20) so it survives a restart. A dictation transcript uses
/// its job's id, so one job can never appear twice.
struct TranscriptEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let text: String
    let date: Date
    /// Where the transcript was made. Entries saved before Voice Hub
    /// recorded it have no `origin` in the file and read as `.unknown`.
    let origin: TranscriptOrigin
    /// With `.server`: the server's name in the list when it made the
    /// transcript. nil otherwise, and for entries from before the server list.
    let originServer: String?

    init(id: UUID = UUID(), text: String, date: Date, origin: TranscriptOrigin = .unknown,
         originServer: String? = nil) {
        self.id = id
        self.text = text
        self.date = date
        self.origin = origin
        self.originServer = origin == .server ? originServer.flatMap(ServerIdentity.clean) : nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, date, origin
        case originServer = "origin_server"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        date = try container.decode(Date.self, forKey: .date)
        origin = try container.decodeIfPresent(TranscriptOrigin.self, forKey: .origin) ?? .unknown
        let server = try container.decodeIfPresent(String.self, forKey: .originServer)
        originServer = origin == .server ? server.flatMap(ServerIdentity.clean) : nil
    }

    /// "2 min ago · on Studio Linux" for the Dashboard.
    func caption(time: String) -> String { origin.caption(time: time, server: originServer) }

    /// Single-line preview snippet for the menu (whitespace collapsed, capped).
    var preview: String {
        let flat = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let maxChars = 44
        guard flat.count > maxChars else { return flat }
        return String(flat.prefix(maxChars)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

enum AppStorageUsage {
    /// Counts allocated local files in app support, including transcript history.
    /// Never follows symlinks or descends into bundled/runtime model stores.
    static func bytes(at root: URL, fileManager: FileManager = .default) -> Int64 {
        guard let entries = fileManager.enumerator(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in entries {
            let name = url.lastPathComponent.lowercased()
            if ["models", "whisper-runtime"].contains(name) {
                entries.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
            if values.isSymbolicLink == true { entries.skipDescendants(); continue }
            if values.isDirectory == true { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

/// Pure retention policy so the "keep newest 20" rule is unit-testable without a
/// filesystem or a live `VoiceAppState`. Newest-first. An entry whose id is
/// already listed is not re-added: a dictation entry carries its job's id, so a
/// retry, a relaunch recovery or a late second answer (server and this Mac) never
/// makes a second row. A transcript identical to the current newest is not
/// re-added either (a deferred re-delivery of the same job).
enum TranscriptHistoryPolicy {
    static let limit = 20

    static func inserting(_ entry: TranscriptEntry,
                          into list: [TranscriptEntry],
                          limit: Int = limit) -> [TranscriptEntry] {
        let clean = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return list }
        if list.contains(where: { $0.id == entry.id }) { return list }
        if list.first?.text == entry.text { return list }
        var out = list
        out.insert(entry, at: 0)
        if out.count > limit { out = Array(out.prefix(limit)) }
        return out
    }
}

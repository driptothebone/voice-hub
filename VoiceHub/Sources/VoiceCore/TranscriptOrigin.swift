import Foundation

// Speech servers (issues #53, #80): where each transcript was made, and the
// rule that only a recording already saved on this Mac is ever sent to a
// speech server.

/// Where a transcript was made. Saved with every Recent entry and every
/// transcribed dictation job. Wire values: `server`, `this_mac`, `unknown`.
/// Which server is saved next to it (`originServer`, its name at the time).
enum TranscriptOrigin: String, CaseIterable, Codable, Equatable {
    /// A Voice Hub server in the speech server list.
    case server = "server"
    /// This Mac's own models (before speech servers, and every fallback).
    case thisMac = "this_mac"
    /// Not recorded: transcripts saved before Voice Hub recorded it.
    case unknown = "unknown"

    /// An unrecognized value reads as `.unknown` without discarding the
    /// containing history entry or job.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TranscriptOrigin(rawValue: raw) ?? .unknown
    }
}

extension TranscriptOrigin {
    /// The Dashboard label (localized), nil when not recorded. `server`:
    /// the name the server had in the list when it made the transcript.
    func label(server: String?) -> String? {
        switch self {
        case .server:
            guard let server, !server.isEmpty else { return L("on a speech server") }
            return L("on %@", server)
        case .thisMac: return L("on this Mac")
        case .unknown: return nil
        }
    }

    /// "2 min ago · on Studio Linux"; just the time when the origin is unknown.
    func caption(time: String, server: String? = nil) -> String {
        guard let label = label(server: server) else { return time }
        return "\(time) · \(label)"
    }
}

/// The audio sent to a server is always a recording already saved on this
/// Mac, in the dictation recordings folder, so a dropped connection, a server
/// failure or a quit never loses it: the same file stays for the next
/// server, the local fallback, a relaunch and Retry.
enum SavedRecording {
    /// The saved recording at `path`, or nil unless it is a non-empty regular
    /// file (not a symlink) directly inside `recordingsDir`. nil means: do not
    /// send anything to a server.
    static func uploadable(path: String, recordingsDir: String,
                           fileManager: FileManager = .default) -> URL? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let folder = URL(fileURLWithPath: recordingsDir, isDirectory: true).standardizedFileURL
        guard file.deletingLastPathComponent().path == folder.path,
              let attributes = try? fileManager.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.int64Value > 0 else { return nil }
        return file
    }
}

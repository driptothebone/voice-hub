import Foundation

// Settings → Models → speech servers (#80 PR 4, #96; design §4): the view
// decisions, Foundation only so the Linux target tests them. The SwiftUI
// views (`SpeechServersSection`, `SettingsSection`) only show what these say.

/// A3/C3: what this Mac does when no server answers. Voice Hub ships with no
/// models, so each kind is read, never assumed; a kind with no local model
/// is never said to run on this Mac.
enum SpeechBackupLine {
    enum Download: Equatable {
        case voice
        case model
        case both
    }

    /// `sttModel`: the Whisper model installed here (nil: none).
    /// `ttsEngine`: the read-aloud engine with a voice here (nil: none).
    /// `noServerYet`: A2 ("Until you add a server, …").
    static func text(sttModel: String?, ttsEngine: String?, noServerYet: Bool) -> (text: String, download: Download?) {
        let lead = noServerYet ? L("Until you add a server, ") : L("If none answers, ")
        switch (sttModel, ttsEngine) {
        case let (stt?, tts?):
            return (lead + L("this Mac does both: speech-to-text (%@), read-aloud (%@).", stt, tts), nil)
        case let (stt?, nil):
            return (lead + L("this Mac does speech-to-text (%@). Read-aloud has no voice on this Mac, so it fails when no server answers.", stt), .voice)
        case let (nil, tts?):
            return (lead + L("this Mac does read-aloud (%@). Speech-to-text has no model on this Mac, so it fails when no server answers.", tts), .model)
        case (nil, nil):
            return (lead + L("speech doesn't work: this Mac has no speech model."), .both)
        }
    }
}

/// C1: one address of a server as the detail shows it.
struct ServerAddressRow: Equatable, Identifiable {
    /// "Local network", "Tailscale" or "Typed address".
    let label: String
    let host: String
    let dnsName: String?
    /// "from the server", "found on this network", "typed".
    let origin: String
    /// Only a typed address is removed by hand (learned ones are replaced by learning).
    let removable: Bool
    var id: String { host + "|" + origin }

    static func rows(_ server: SpeechServer) -> [ServerAddressRow] {
        server.addresses.map { record in
            let reported = server.addresses.contains { $0.host == record.host && $0.source == .server }
            let label: String
            if record.source == .typed && !reported {
                label = L("Typed address")
            } else {
                label = record.network == .tailscale ? L("Tailscale") : L("Local network")
            }
            let origin: String
            switch record.source {
            case .server: origin = L("from the server")
            case .found: origin = L("found on this network")
            case .typed: origin = L("typed")
            }
            return ServerAddressRow(label: label, host: record.host, dnsName: record.dnsName, origin: origin,
                                    removable: record.source == .typed && server.addresses.count > 1)
        }
    }
}

/// D: Rename. Names are display only; two servers may share one.
enum ServerRename {
    enum Check: Equatable {
        case ok
        /// D2: Save is disabled.
        case tooLong
        /// D3: allowed, with a note.
        case duplicate(String)
    }

    static func check(_ raw: String, id: String, in settings: SpeechServerSettings) -> Check {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= SpeechServer.maximumNameLength else { return .tooLong }
        guard !name.isEmpty else { return .ok }
        if let other = settings.servers.first(where: {
            $0.id != id && $0.displayName.caseInsensitiveCompare(name) == .orderedSame
        }) {
            return .duplicate(other.displayName)
        }
        return .ok
    }
}

/// E6: revoking one of the Mac server's paired devices (keys).
enum DeviceWords {
    /// E6, and E6b when it is the last usable key while a network is on.
    static func revokeMessage(_ key: APIKey, keys: [APIKey], remoteOn: Bool, now: Date) -> String {
        var text = L("%@ can't use speech on this Mac any more. Apps using that key stop at their next request. This can't be undone. To allow it again, add a device.", key.name)
        let othersUsable = keys.contains { $0.id != key.id && $0.isUsable(at: now) }
        if remoteOn, key.isUsable(at: now), !othersUsable {
            text += " " + L("This is the last key, so Local network and Tailscale close until you add a device.")
        }
        return text
    }
}

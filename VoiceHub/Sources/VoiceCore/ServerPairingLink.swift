import Foundation

// The client side of one-time pairing (#96, design §3): reading a
// `voicehub://pair?…` link, and the name this Mac asks to be paired under.
// Foundation only, so the Linux target tests it against the links the
// server makes (`PairingLink.make`).

/// A `voicehub://pair` link as the server makes it: the code, which server
/// it belongs to and where to find it. Opening one only fills in the Add
/// form; nothing is sent until the person presses Connect, and the code is
/// sent only to an address whose `/health` `id` is `serverID`.
struct ServerPairingLink: Equatable, CustomStringConvertible, CustomReflectable {
    /// The code as typed by the server (`K7QM2XFD`, no dash).
    let code: String
    /// The server ID (canonical UUID).
    let serverID: String
    /// The server's own name, cleaned; nil when the link has none.
    let name: String?
    /// `linux` or `macos`; nil when missing or unknown.
    let platform: String?
    let port: Int
    /// Numeric addresses on the Local network or Tailscale, Local network
    /// first (the §2 order), at most `PairingLink.maximumAddresses`.
    let addresses: [String]

    /// The link, or nil when it can't be used: another scheme or host, a
    /// missing or repeated `code`, `id` or `port`, an `id` that is not a
    /// UUID, a code of the wrong shape, no address, more than
    /// `PairingLink.maximumAddresses`, or an address that is not numeric or
    /// not on the Local network or Tailscale (a public or loopback one).
    /// Parameters this build doesn't know are ignored (links are additive,
    /// like the API).
    static func parse(_ url: URL) -> ServerPairingLink? {
        parse(url.absoluteString)
    }

    static func parse(_ raw: String) -> ServerPairingLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096, let components = URLComponents(string: text),
              components.scheme?.lowercased() == "voicehub", components.host?.lowercased() == "pair",
              components.path.isEmpty || components.path == "/",
              components.user == nil, components.password == nil, components.port == nil, components.fragment == nil,
              let items = components.queryItems else { return nil }

        func single(_ name: String) -> String?? {
            let values = items.filter { $0.name == name }
            guard values.count <= 1 else { return .some(nil) } // repeated: unusable
            guard let item = values.first else { return .none }
            return .some(item.value)
        }
        guard case .some(let rawCode?) = single("code"), let code = PairingWindow.normalized(rawCode),
              case .some(let rawID?) = single("id"), let serverID = ServerInfoReport.canonicalID(rawID),
              case .some(let rawPort?) = single("port"), let port = Int(rawPort), (1...65535).contains(port),
              String(port) == rawPort else { return nil }
        var name: String?
        switch single("name") {
        case .some(let value?): name = ServerIdentity.clean(value)
        case .some(nil): return nil
        case .none: break
        }
        var platform: String?
        switch single("platform") {
        case .some(let value?): platform = ["linux", "macos"].contains(value) ? value : nil
        case .some(nil): return nil
        case .none: break
        }

        let raws = items.filter { $0.name == "a" }
        guard !raws.isEmpty, raws.count <= PairingLink.maximumAddresses else { return nil }
        var lan: [String] = []
        var tailscale: [String] = []
        for item in raws {
            guard let value = item.value, let host = ServerAddress.normalizedHost(value) else { return nil }
            switch ClientNetworkKind.classify(host) {
            case .lan?: if !lan.contains(host) { lan.append(host) }
            case .tailscale?: if !tailscale.contains(host) { tailscale.append(host) }
            default: return nil
            }
        }
        return ServerPairingLink(code: String(decoding: code, as: UTF8.self), serverID: serverID, name: name,
                                 platform: platform, port: port, addresses: lan + tailscale)
    }

    /// "Local network 192.0.2.10 · Tailscale 100.64.0.5" (B4l).
    var addressLine: String {
        addresses.map { host in
            let label = ClientNetworkKind.classify(host) == .tailscale ? L("Tailscale") : L("Local network")
            return "\(label) \(host)"
        }.joined(separator: " · ")
    }

    // The code is a password for 5 minutes: never in a log or `dump`.
    var description: String {
        "ServerPairingLink(\(name ?? serverID), \(addresses.count) addresses, port \(port))"
    }

    var customMirror: Mirror {
        Mirror(self, children: ["serverID": serverID, "name": name as Any, "addresses": addresses, "port": port])
    }
}

/// The name this Mac asks to be paired under (`voice-hub --yes pair <name>`): the
/// Mac's name made safe for key names (`APIKeyStore.validName`), so the
/// command shown can be pasted as it is.
enum ThisMacPairingName {
    static let fallback = "this-mac"

    /// "Alex's MacBook Pro" → `alexs-macbook-pro`; `studio.local` →
    /// `studio`. Apostrophes are dropped, every other run of characters a key
    /// name can't hold becomes one `-`, and the result is at most 64
    /// characters. `this-mac` when nothing is left.
    static func from(_ raw: String?) -> String {
        var text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix(".local") { text.removeLast(".local".count) }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        var out = ""
        var dash = false
        for character in text {
            if character == "'" || character == "\u{2019}" { continue }
            if allowed.contains(character) {
                out.append(character)
                dash = false
            } else if !dash {
                out.append("-")
                dash = true
            }
        }
        let trimmed = String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-.")).prefix(64))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? fallback : trimmed
    }
}

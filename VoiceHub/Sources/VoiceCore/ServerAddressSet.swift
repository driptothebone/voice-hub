import Foundation
import VoiceHubControl
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// One speech server, several addresses (issue #80, design §1–2): the address
// records a client keeps per server, what it reads from a server's
// `/health` and `/server/info`, and the proof a binding needs. Foundation
// only, so the Linux target tests it against the server's own answers.

/// Address rules. The server refuses DNS names in `Host` (MagicDNS names
/// included), so only numeric addresses are accepted.
enum ServerAddress {
    /// The address without surrounding spaces or IPv6 brackets, IPv6 in lower
    /// case, or nil when it is not a numeric IPv4/IPv6 address. Zone ids
    /// (`%en0`), ports and names are refused.
    static func normalizedHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), text.hasSuffix("]"), text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty, text.count <= 45 else { return nil }
        // Darwin's inet_pton accepts a scoped address ("2001:db8::1%en0"), glibc
        // does not: refuse any zone id explicitly, on every platform.
        guard !text.contains("%") else { return nil }
        if text.contains(":") {
            var storage = in6_addr()
            guard inet_pton(AF_INET6, text, &storage) == 1 else { return nil }
            return text.lowercased()
        }
        // inet_pton accepts only the dotted quad (no "100.1", no octal/hex forms).
        var storage = in_addr()
        guard inet_pton(AF_INET, text, &storage) == 1 else { return nil }
        return text
    }
}

/// Keys of a saved JSON object, for the exact format check.
struct SavedKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }

    /// No key outside `allowed`, every key of `required`.
    static func check(_ container: KeyedDecodingContainer<SavedKey>, allowed: Set<String>,
                      required: Set<String>) throws {
        let keys = Set(container.allKeys.map(\.stringValue))
        guard keys.isSubset(of: allowed), required.isSubset(of: keys) else {
            throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath,
                                                    debugDescription: "not a saved speech server"))
        }
    }

    /// Absent is nil; a JSON null is another format (this build never writes one).
    static func decodeIfPresentNotNull<T: Decodable>(_ type: T.Type, _ container: KeyedDecodingContainer<SavedKey>,
                                                     _ key: String) throws -> T? {
        let key = SavedKey(key)
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) {
            throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath + [key],
                                                    debugDescription: "null"))
        }
        return try container.decode(T.self, forKey: key)
    }
}

/// Which network a server address is on.
enum ServerNetwork: String, Codable, CaseIterable, Equatable {
    case lan, tailscale

    /// Tailscale for `100.64.0.0/10` and `fd7a:115c:a1e0::/48` (the
    /// server's own rule, `ClientNetworkKind`), the local network otherwise.
    static func classify(_ host: String) -> ServerNetwork {
        ClientNetworkKind.classify(host) == .tailscale ? .tailscale : .lan
    }
}

/// Where an address came from.
enum ServerAddressSource: String, Codable, CaseIterable, Equatable {
    /// Reported by the server in `/server/info` after binding. Every learn
    /// replaces all of them with what the server reports now.
    case server
    /// Found on this network (Bonjour, #80 PR 5), refreshed while visible.
    case found
    /// Typed by the user. Only the user removes it.
    case typed
}

/// One address of a server, as saved in `speech.servers` → `addresses`.
/// Decoding is an exact check: other keys, a missing key, another JSON type
/// or an unknown network or source is another format and throws.
struct ServerAddressRecord: Codable, Equatable {
    static let maximumDNSNameLength = 253

    /// A numeric address as `ServerAddress.normalizedHost` returns it.
    var host: String
    var network: ServerNetwork
    var source: ServerAddressSource
    /// The MagicDNS name of a Tailscale address, used only to find the
    /// server again if its address changes; never sent as `Host`.
    var dnsName: String?

    init(host: String, network: ServerNetwork, source: ServerAddressSource, dnsName: String? = nil) {
        self.host = host
        self.network = network
        self.source = source
        self.dnsName = dnsName
    }

    private enum CodingKeys: String, CodingKey { case host, network, source, dnsName = "dns_name" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SavedKey.self)
        try SavedKey.check(container, allowed: ["host", "network", "source", "dns_name"],
                           required: ["host", "network", "source"])
        host = try container.decode(String.self, forKey: SavedKey("host"))
        network = try container.decode(ServerNetwork.self, forKey: SavedKey("network"))
        source = try container.decode(ServerAddressSource.self, forKey: SavedKey("source"))
        dnsName = try SavedKey.decodeIfPresentNotNull(String.self, container, "dns_name")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(host, forKey: .host)
        try container.encode(network, forKey: .network)
        try container.encode(source, forKey: .source)
        try container.encodeIfPresent(dnsName, forKey: .dnsName)
    }

    /// A DNS name in lower case without a final dot, or nil: letters,
    /// digits, `-` and `.` only, labels of 1–63 characters, at most 253.
    static func normalizedDNSName(_ raw: String) -> String? {
        var name = raw.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.count <= maximumDNSNameLength else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        for label in name.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count), label.allSatisfy(allowed.contains),
                  label.first != "-", label.last != "-" else { return nil }
        }
        return name
    }
}

/// The host that answered last on one network (`speech.servers` →
/// `last_path`). A network fingerprint is this Mac's primary interface name
/// and IPv4 subnet (e.g. `en0|198.51.100.0/24`), never an SSID.
struct ServerNetworkPath: Codable, Equatable {
    static let maximumFingerprintLength = 96

    var fingerprint: String
    var host: String

    init(fingerprint: String, host: String) {
        self.fingerprint = fingerprint
        self.host = host
    }

    private enum CodingKeys: String, CodingKey { case fingerprint, host }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SavedKey.self)
        try SavedKey.check(container, allowed: ["fingerprint", "host"], required: ["fingerprint", "host"])
        fingerprint = try container.decode(String.self, forKey: SavedKey("fingerprint"))
        host = try container.decode(String.self, forKey: SavedKey("host"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fingerprint, forKey: .fingerprint)
        try container.encode(host, forKey: .host)
    }

    /// Printable ASCII without spaces, 1–96 characters.
    static func isValidFingerprint(_ value: String) -> Bool {
        (1...maximumFingerprintLength).contains(value.unicodeScalars.count)
            && value.unicodeScalars.allSatisfy { (0x21...0x7e).contains($0.value) }
    }
}

/// What a server's `GET /server/info` says (design §1), as a client reads
/// it. Fields are additive on the wire: unknown fields are ignored, an
/// address that is not numeric, on another network, or classified
/// differently than its number says is dropped.
struct ServerInfoReport: Equatable {
    struct Address: Equatable {
        let host: String
        let network: ServerNetwork
        let dnsName: String?
        let open: Bool
        let reason: String?
    }

    /// What the server offers (`models`): its usable Whisper models and how
    /// many voices each read-aloud engine has. Read only from the exact
    /// shape the server writes; anything else is nil (not known), never a
    /// guess, so a kind it does not report is still asked (#80 PR 3).
    struct Offers: Equatable {
        let stt: [String]
        let kokoroVoices: Int
        let piperVoices: Int

        var speechToText: Bool { !stt.isEmpty }

        /// Read-aloud with `engine` (`kokoro`/`piper`), or with any engine
        /// when nil. An engine name this build does not know is not judged.
        func readAloud(engine: String?) -> Bool {
            switch engine?.lowercased() {
            case "kokoro"?: return kokoroVoices > 0
            case "piper"?: return piperVoices > 0
            case nil, ""?: return kokoroVoices > 0 || piperVoices > 0
            default: return true
            }
        }

        static func parse(_ value: JSONValue?) -> Offers? {
            guard let object = value?.objectValue, let stt = object["stt"]?.arrayValue,
                  let tts = object["tts"]?.objectValue,
                  let kokoro = tts["kokoro"]?.intValue, let piper = tts["piper"]?.intValue,
                  kokoro >= 0, piper >= 0 else { return nil }
            let models = stt.compactMap(\.stringValue)
            guard models.count == stt.count else { return nil }
            return Offers(stt: models, kokoroVoices: kokoro, piperVoices: piper)
        }
    }

    /// The server ID, canonical (lower-case UUID).
    let id: String
    let name: String?
    let platform: String?
    let version: String?
    let port: Int?
    let addresses: [Address]
    /// The calling key's name (`key.name`), cleaned (`cleanKeyName`); nil
    /// for the keyless loopback caller or a name this build would not keep.
    let keyName: String?
    /// nil when `models` is missing or not in the server's shape.
    var offers: Offers? = nil

    /// nil unless `data` is a JSON object with a server ID that is a UUID.
    static func parse(_ data: Data) -> ServerInfoReport? {
        guard JSONValue.checkNesting(data) == .ok,
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = json.objectValue,
              let id = object["id"]?.stringValue.flatMap(canonicalID) else { return nil }
        var addresses: [Address] = []
        for entry in object["addresses"]?.arrayValue ?? [] {
            guard let address = entry.objectValue,
                  let raw = address["address"]?.stringValue, let host = ServerAddress.normalizedHost(raw),
                  ClientNetworkKind.classify(host) != .loopback,
                  let network = address["network"]?.stringValue.flatMap(ServerNetwork.init(rawValue:)),
                  network == .classify(host) else { continue }
            let dnsName = network == .tailscale
                ? address["dns_name"]?.stringValue.flatMap(ServerAddressRecord.normalizedDNSName) : nil
            addresses.append(Address(host: host, network: network, dnsName: dnsName,
                                     open: address["open"]?.boolValue ?? false,
                                     reason: address["reason"]?.stringValue))
        }
        return ServerInfoReport(id: id, name: object["name"]?.stringValue.flatMap(ServerIdentity.clean),
                                platform: object["platform"]?.stringValue, version: object["version"]?.stringValue,
                                port: object["port"]?.intValue, addresses: addresses,
                                keyName: object["key"]?["name"]?.stringValue.flatMap(cleanKeyName),
                                offers: Offers.parse(object["models"]))
    }

    /// The lower-case form of a UUID, or nil.
    static func canonicalID(_ raw: String) -> String? {
        UUID(uuidString: raw).map { $0.uuidString.lowercased() }
    }

    /// A key name as the server makes them (`APIKeyStore.validName`: 1–64
    /// letters, digits, `.`, `_`, `-`), or nil. A name that starts like a
    /// key secret (`vhk_`) is never kept, so nothing that may be a secret
    /// reaches the preferences.
    static func cleanKeyName(_ raw: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard (1...64).contains(raw.count), raw.allSatisfy(allowed.contains),
              !raw.lowercased().hasPrefix("vhk_") else { return nil }
        return raw
    }
}

/// What `GET /health` says about who answers: only a candidate (design §2).
/// `/health` is open to anyone on the network, so this is never saved and
/// never binds or merges anything by itself.
enum ServerHealthCandidate: Equatable {
    /// No `id`: an older server (legacy mode); `/server/info` is not asked.
    case olderServer
    /// The server says it is `id`. Held in memory only.
    case candidate(String)

    /// nil unless `data` is a JSON object (a `/health` answer). An `id` that
    /// is not a UUID counts as none.
    static func parse(_ data: Data) -> ServerHealthCandidate? {
        guard JSONValue.checkNesting(data) == .ok,
              let object = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue else { return nil }
        guard let id = object["id"]?.stringValue.flatMap(ServerInfoReport.canonicalID) else { return .olderServer }
        return .candidate(id)
    }
}

/// Why nothing was bound, learned or merged. Each leaves the list as it was.
enum ServerBindingError: Error, Equatable {
    /// `/health` gave no `id`: an older server, never bound (legacy mode).
    case olderServer
    /// `/server/info` names another server than `/health` did, or a bound
    /// entry's server answers with another ID.
    case otherDevice
    /// Another entry is already bound to this server ID (the "same server"
    /// message names it). Nothing is bound.
    case sameServer(entryID: String)
    /// Learning, adding an address or a path needs a bound entry.
    case unbound
    case unknownEntry
    /// A damaged entry is never changed by a check.
    case damagedEntry
    /// The address is not numeric, or is this machine's loopback.
    case invalidAddress
    /// More than `SpeechServer.maximumAddresses` addresses.
    case tooManyAddresses
    /// More than `SpeechServerSettings.maximumServers` servers.
    case tooManyServers
    /// A network fingerprint this build would not save.
    case invalidNetwork
}

/// The proof the binding steps (design §2) produce: the `/health` candidate
/// and the `/server/info` answer agree. Only `verify` makes one, so a
/// `/health` or Bonjour ID alone can never bind an entry or merge an
/// address. The caller asks `/server/info` only with the entry's own key,
/// after the Connect probes accepted that key (#80 PR 3).
struct VerifiedServerIdentity: Equatable {
    let serverID: String
    /// The reported addresses as `source: server` records, in the order
    /// reported, one per host, closed ones included (they show their reason).
    let addresses: [ServerAddressRecord]
    let keyName: String?
    let reportedName: String?

    private init(serverID: String, addresses: [ServerAddressRecord], keyName: String?, reportedName: String?) {
        self.serverID = serverID
        self.addresses = addresses
        self.keyName = keyName
        self.reportedName = reportedName
    }

    /// Binding step 3: the candidate from `/health` and the ID in `info`
    /// must be the same server.
    static func verify(health: ServerHealthCandidate, info: ServerInfoReport) -> Result<VerifiedServerIdentity, ServerBindingError> {
        guard case .candidate(let candidate) = health else { return .failure(.olderServer) }
        guard candidate == info.id else { return .failure(.otherDevice) }
        var seen = Set<String>()
        var records: [ServerAddressRecord] = []
        for address in info.addresses where seen.insert(address.host).inserted {
            records.append(ServerAddressRecord(host: address.host, network: address.network, source: .server,
                                               dnsName: address.dnsName))
        }
        return .success(VerifiedServerIdentity(serverID: info.id, addresses: records, keyName: info.keyName,
                                                reportedName: info.name))
    }
}

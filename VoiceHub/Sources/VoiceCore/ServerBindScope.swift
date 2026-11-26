import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Network)
import Network
#endif

/// Independent remote client allowlists. The listener is bound to loopback
/// unless at least one remote network is enabled; admission is by peer IP.
struct ServerBindScope: Equatable {
    var lan: Bool = false
    var tailscale: Bool = false

    static let loopback = ServerBindScope()
    static let network = ServerBindScope(lan: true, tailscale: true)
    static let lanOnly = ServerBindScope(lan: true)
    static let tailscaleOnly = ServerBindScope(tailscale: true)
    static let lanKey = "server.allowLAN"
    static let tailscaleKey = "server.allowTailscale"
    static let legacyKey = "server.bindScope"

    var bindHost: String? { lan || tailscale ? nil : "127.0.0.1" }
    /// At least one remote switch is on.
    var allowsRemote: Bool { lan || tailscale }

    static func resolve(savedLAN: Bool?, savedTailscale: Bool?, legacy: String?) -> ServerBindScope {
        // Only an explicit old network selection widens access. Older enabled
        // installs without a bind-scope choice remain loopback.
        let migrated = legacy == "network"
        return ServerBindScope(lan: savedLAN ?? migrated, tailscale: savedTailscale ?? migrated)
    }

    static func load(defaults: UserDefaults = .standard) -> ServerBindScope {
        let policy = resolve(savedLAN: defaults.object(forKey: lanKey) as? Bool,
                             savedTailscale: defaults.object(forKey: tailscaleKey) as? Bool,
                             legacy: defaults.string(forKey: legacyKey))
        save(policy, defaults: defaults)
        return policy
    }

    static func save(_ policy: ServerBindScope, defaults: UserDefaults = .standard) {
        defaults.set(policy.lan, forKey: lanKey)
        defaults.set(policy.tailscale, forKey: tailscaleKey)
    }

    /// What the listener actually opens: the configured switches only while a
    /// usable API key exists; otherwise this Mac only ("create a key first").
    func effective(hasUsableRemoteKey: Bool) -> ServerBindScope {
        hasUsableRemoteKey ? self : .loopback
    }

    func allows(_ kind: ClientNetworkKind?) -> Bool {
        switch kind {
        case .loopback: return true
        case .lan: return lan
        case .tailscale: return tailscale
        case nil: return false
        }
    }

    /// The remote network a peer belongs to when that network's own switch is
    /// off (#89). Such a caller gets `403 network_closed` at once instead of a
    /// bare close. Loopback, unknown sources (public, container bridges) and
    /// networks whose switch is on but which lack a key are never named here.
    func closedNetwork(for kind: ClientNetworkKind?) -> ClientNetworkKind? {
        switch kind {
        case .lan where !lan: return .lan
        case .tailscale where !tailscale: return .tailscale
        default: return nil
        }
    }
}

/// An interface's own network (address + netmask, both 4 or 16 bytes).
struct InterfaceSubnet: Equatable {
    let address: [UInt8]
    let mask: [UInt8]

    /// `bytes` lies in this network (same family, same masked prefix).
    func contains(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == address.count, mask.count == address.count else { return false }
        for index in bytes.indices where bytes[index] & mask[index] != address[index] & mask[index] {
            return false
        }
        return true
    }
}

/// Container and virtual-machine bridges (#89): Docker (`docker0`, `br-…`,
/// `veth…`), libvirt (`virbr…`), CNI, Podman and LXC. Their private addresses
/// are not the Local network: they are never listed as a place other devices
/// reach the API, and peers inside their subnets never count as LAN clients.
enum ContainerBridges {
    static let namePrefixes = ["docker", "br-", "veth", "virbr", "cni", "podman", "lxcbr"]

    static func isContainerBridge(_ interfaceName: String) -> Bool {
        let name = interfaceName.lowercased()
        return namePrefixes.contains { name.hasPrefix($0) }
    }
}

enum ClientNetworkKind: String {
    case loopback, lan, tailscale

    /// Parse only numeric peer addresses; never treat a hostname or a malformed
    /// value as local. IPv4-mapped IPv6 goes through the IPv4 allowlist.
    static func classify(_ raw: String) -> ClientNetworkKind? {
        classify(raw, excluding: [])
    }

    /// As `classify`, but a peer inside one of `excluded` (the container
    /// bridges' subnets) is not a Local network or Tailscale client: it is
    /// unknown, so it is refused like any other unlisted source. Loopback is
    /// never excluded.
    static func classify(_ raw: String, excluding excluded: [InterfaceSubnet]) -> ClientNetworkKind? {
        guard let (kind, bytes) = classifyWithBytes(raw) else { return nil }
        if kind != .loopback, excluded.contains(where: { $0.contains(bytes) }) { return nil }
        return kind
    }

    /// The class plus the address bytes the exclusion is checked against
    /// (4 bytes for IPv4 and IPv4-mapped IPv6, 16 otherwise).
    private static func classifyWithBytes(_ raw: String) -> (ClientNetworkKind, [UInt8])? {
        let address = String(raw.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        var v4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let bytes = withUnsafeBytes(of: &v4) { Array($0) }
            return classifyIPv4(bytes).map { ($0, bytes) }
        }
        var v6 = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if bytes.prefix(12) == [UInt8](repeating: 0, count: 10) + [0xff, 0xff] {
            let mapped = Array(bytes[12..<16])
            return classifyIPv4(mapped).map { ($0, mapped) }
        }
        return classifyIPv6(bytes).map { ($0, bytes) }
    }

    private static func classifyIPv6(_ bytes: [UInt8]) -> ClientNetworkKind? {
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return .loopback }
        // Tailscale's ULA range is a subset of fc00::/7: test it first.
        if bytes.prefix(6) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }
        if bytes[0] == 0xfc || bytes[0] == 0xfd ||
            (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) { return .lan }
        return nil
    }

    private static func classifyIPv4(_ b: [UInt8]) -> ClientNetworkKind? {
        if b[0] == 127 { return .loopback }
        if b[0] == 100 && (b[1] & 0xc0) == 0x40 { return .tailscale }
        if b[0] == 10 || (b[0] == 172 && (b[1] & 0xf0) == 16) ||
            (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254) { return .lan }
        return nil
    }
}

enum NetworkLaunchOverrides {
    static func enabled(environment: [String: String]) -> Bool? {
        guard let raw = environment["VOICEHUB_SERVER_ENABLED"]?.lowercased() else { return nil }
        if ["1", "true", "yes", "on"].contains(raw) { return true }
        if ["0", "false", "no", "off"].contains(raw) { return false }
        return nil
    }

    static func bindScope(environment: [String: String]) -> ServerBindScope? {
        switch environment["VOICEHUB_SERVER_BIND"]?.lowercased() {
        case "loopback": return .loopback
        case "network": return .network
        case "lan": return .lanOnly
        case "tailscale": return .tailscaleOnly
        default: return nil
        }
    }

    static func port(environment: [String: String], stored: Int?, default defaultPort: Int) -> Int {
        let requested = environment["VOICEHUB_SERVER_PORT"].flatMap(Int.init) ?? stored ?? defaultPort
        return min(65535, max(1024, requested))
    }

    /// `VOICEHUB_SERVER_TOKEN`: becomes the in-memory `env-override` key.
    static func token(environment: [String: String], stored: String?) -> String {
        (environment["VOICEHUB_SERVER_TOKEN"] ?? stored ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import VoiceHubControl

/// The secret of a key just created in Settings. Shown once, never saved.
struct FreshAPIKeySecret: Equatable {
    let name: String
    let secret: String
}

// Network status, the access log and API key management for the control
// channel and Settings (spec §3 WP-B). Other work areas call the two JSON
// builders (status, doctor), so keep their signatures.
extension VoiceAppState {
    /// NetworkStatus JSON (spec §3 `network.status`). Main thread.
    /// `tailscaleDNSName` is the MagicDNS name looked up off the main queue
    /// (`network.status` does that first); other callers get the last known one.
    func networkStatusJSON(tailscaleDNSName: String? = TailscaleDNSName.shared.lastKnown) -> JSONValue {
        Self.networkStatusJSON(networkStatusInput(tailscaleDNSName: tailscaleDNSName))
    }

    /// What `network.status` and `GET /server/info` are built from. Main thread.
    func networkStatusInput(tailscaleDNSName: String?) -> NetworkStatusInput {
        NetworkStatusInput(
            enabled: serverEnabled, listenerState: serverListenerState, address: serverAddress,
            port: serverPort, requireLocalKey: requireLocalKey, scope: serverBindScope,
            keys: apiKeys.all(), now: Date(), interfaceAddresses: NetworkInterfaces.addresses(),
            server: .current, tailscaleDNSName: tailscaleDNSName, pairing: pairing.pending, discovery: discoveryState)
    }

    /// The Local network / Tailscale switches may open: a usable key exists,
    /// or a pairing code is waiting (#96).
    var remoteMayOpen: Bool { apiKeys.hasUsableRemoteKey() || pairing.isOpen }

    // MARK: - Pairing (#96, main thread)

    /// `pairing.open`: a one-time code for `client`, valid 5 minutes. The key
    /// is made only when the code is used. `replace` (`--yes`) lets a name
    /// that is already paired be paired again; its old key is revoked when
    /// the new code is used. Opens the switched-on networks at once.
    func openPairing(client: String, replace: Bool) throws -> JSONValue {
        let name: String
        do { name = try APIKeyStore.validName(client) } catch { throw KeysControlCommands.controlError(error) }
        guard serverEnabled else {
            throw ControlError(.unavailable, "The local API is off, so no device can reach this machine.",
                               hint: "voice-hub --yes network api on")
        }
        guard serverBindScope.allowsRemote else {
            throw ControlError(.unavailable,
                               "Neither Local network nor Tailscale is on, so no device can reach this machine.",
                               hint: "voice-hub --yes network lan on (or: voice-hub --yes network tailscale on)")
        }
        let existing = apiKeys.all().first {
            $0.revokedAt == nil && $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
        if let existing {
            guard !existing.ephemeral else {
                throw ControlError(.invalidArgument,
                                   "\(existing.name) is the temporary key from VOICEHUB_SERVER_TOKEN. Pick another name.")
            }
            guard replace else {
                throw ControlError(.confirmationRequired,
                                   "\(existing.name) is already paired. Pairing it again replaces its key when the new code is used.",
                                   hint: "voice-hub --yes pair \(existing.name)")
            }
        }
        guard let opened = pairing.open(client: existing?.name ?? name, replace: existing != nil) else {
            throw ControlError(.failed, APIKeyStoreError.randomUnavailable.message)
        }
        // Never the code: diagnostics hold no secrets.
        logDiagnostic("Pairing: a code for \(opened.pending.client) is waiting for 5 minutes"
                      + (existing != nil ? "; it replaces that device's key when used" : ""))
        apiKeysDidChange()
        let input = networkStatusInput(tailscaleDNSName: TailscaleDNSName.shared.lastKnown)
        return Self.pairingOpenedJSON(code: opened.code, pending: opened.pending, input: input)
    }

    /// `pairing.close` (#101, `voice-hub pair --cancel`): ends the code that
    /// is waiting, like Settings' Cancel; the networks close again unless a
    /// key keeps them open. Never the code in the answer or the log.
    func closePairing() -> JSONValue {
        guard let pending = pairing.pending else { return ["closed": false, "client": nil] }
        pairing.close()
        logDiagnostic("Pairing: the code for \(pending.client) was cancelled")
        apiKeysDidChange()
        return ["closed": true, "client": .string(pending.client)]
    }

    /// Makes the key for a used code (`POST /pair`): both scopes, never
    /// expires, the old key of that name revoked in the same write when asked.
    func completePairing(_ pending: PairingWindow.Pending) throws -> (key: APIKey, secret: String) {
        let created = try apiKeys.create(name: pending.client, scopes: [.stt, .tts], expiresAt: nil,
                                         replacing: pending.replace)
        logDiagnostic("Pairing: \(created.key.name) is paired (key \(created.key.id))"
                      + (pending.replace ? "; its old key is revoked" : ""))
        apiKeysDidChange()
        return created
    }

    // MARK: - Key management (main thread)

    /// Creates a key; the caller shows `secret` once. Settings and the control
    /// channel both come through here so the listener follows at once.
    func createAPIKey(name: String, scopes: [APIScope], expiresAt: Date?) throws -> (key: APIKey, secret: String) {
        let created = try apiKeys.create(name: name, scopes: scopes, expiresAt: expiresAt)
        logDiagnostic("API key created: \(created.key.name) (\(created.key.id)) scopes=\(created.key.scopes.map(\.rawValue).joined(separator: ","))")
        apiKeysDidChange()
        return created
    }

    /// Revokes the key named by a person (`keys revoke <name|id>`).
    func revokeAPIKey(_ nameOrID: String) throws -> APIKey {
        try apiKeyRevoked(apiKeys.revoke(nameOrID))
    }

    /// Revokes exactly the key with this id (Settings, which shows the key
    /// itself), never another key that happens to be named like the id.
    func revokeAPIKey(id: String) throws -> APIKey {
        try apiKeyRevoked(apiKeys.revoke(id: id))
    }

    private func apiKeyRevoked(_ key: APIKey) -> APIKey {
        logDiagnostic("API key revoked: \(key.name) (\(key.id))")
        if freshAPIKeySecret?.name == key.name { freshAPIKeySecret = nil }
        apiKeysDidChange()
        return key
    }

    func renameAPIKey(_ nameOrID: String, to name: String) throws -> APIKey {
        let key = try apiKeys.rename(nameOrID, to: name)
        logDiagnostic("API key renamed: \(key.id) is now \(key.name)")
        apiKeysDidChange()
        return key
    }

    /// At least one key can open Local network / Tailscale right now.
    var hasUsableAPIKey: Bool {
        let now = Date()
        return apiKeyList.contains { $0.isUsable(at: now) }
    }

    // MARK: - JSON (pure, tested)

    struct NetworkStatusInput {
        var enabled: Bool
        var listenerState: VoiceModelsServer.ListenerState
        var address: String
        var port: Int
        var requireLocalKey: Bool
        var scope: ServerBindScope
        var keys: [APIKey]
        var now: Date
        var interfaceAddresses: [(address: String, kind: ClientNetworkKind)]
        /// Who this server is (issue #80). Tests pass their own.
        var server: ServerSelf = ServerSelf(id: nil, name: nil, platform: ServerIdentity.platform, version: nil)
        /// The MagicDNS name, or nil when `tailscale` is missing or reports none.
        var tailscaleDNSName: String?
        /// A pairing code waiting for its device (#96); never the code.
        var pairing: PairingWindow.Pending? = nil
        /// Found on this network: `on`, `off` or `unavailable` (Linux without Avahi).
        var discovery: ServerDiscovery.State = .off
    }

    /// The `server` object of `network status` and the identity half of
    /// `GET /server/info`.
    struct ServerSelf: Equatable {
        var id: String?
        var name: String?
        var platform: String
        var version: String?

        static var current: ServerSelf {
            let version = AppBundleInfo.infoDictionary?["CFBundleShortVersionString"] as? String
            return ServerSelf(id: ServerIdentity.currentID, name: ServerIdentity.current,
                              platform: ServerIdentity.platform, version: version)
        }

        var json: JSONValue {
            ["id": .optional(id), "name": .optional(name), "platform": .string(platform),
             "version": .optional(version)]
        }
    }

    /// Why a remote network is open or closed, as `network status` reports it:
    /// `open`, `switch_off`, `api_off`, `no_keys` or `failed`. A waiting
    /// pairing code opens it with no key yet (#96).
    static func remoteReason(_ kind: ClientNetworkKind, _ input: NetworkStatusInput) -> String {
        let on = kind == .lan ? input.scope.lan : input.scope.tailscale
        if !on { return "switch_off" }
        if !input.enabled { return "api_off" }
        if input.pairing == nil, !input.keys.contains(where: { $0.isUsable(at: input.now) }) { return "no_keys" }
        if case .failed = input.listenerState { return "failed" }
        return "open"
    }

    /// Whether that network admits callers right now.
    static func remoteOpen(_ kind: ClientNetworkKind, _ input: NetworkStatusInput) -> Bool {
        remoteReason(kind, input) == "open" && input.enabled && input.listenerState == .ready
    }

    /// `devices` (issue #80): the active keys, each with what it may do and
    /// its last use (`last_client` is `loopback`, `lan` or `tailscale`). The
    /// same keys and values as `keys list` shows with `status: active`; never
    /// a secret, salt, hash or client address.
    static func devicesJSON(_ keys: [APIKey], now: Date) -> JSONValue {
        .array(keys.filter { $0.status(at: now) == .active }.map { key in
            [
                "id": .string(key.id),
                "name": .string(key.name),
                "scopes": .array(key.scopes.map { .string($0.rawValue) }),
                "expires_at": ControlTime.string(key.expiresAt),
                "last_used_at": ControlTime.string(key.lastUsedAt),
                "last_client": .optional(key.lastClient),
            ]
        })
    }

    static func networkStatusJSON(_ input: NetworkStatusInput) -> JSONValue {
        let state: String
        var error: JSONValue = .null
        switch input.listenerState {
        case .ready: state = "ready"
        case .starting: state = "starting"
        case .failed(let message): state = "failed"; error = .string(message)
        case .stopped: state = "stopped"
        }
        let ready = input.enabled && input.listenerState == .ready
        let usable = input.keys.filter { $0.isUsable(at: input.now) }.count
        func remote(_ kind: ClientNetworkKind, on: Bool) -> JSONValue {
            let addresses = input.interfaceAddresses.filter { $0.kind == kind }.map { JSONValue.string($0.address) }
            var entry: [String: JSONValue] = ["switch": .bool(on), "open": .bool(remoteOpen(kind, input)),
                                              "reason": .string(remoteReason(kind, input)), "addresses": .array(addresses)]
            // Issue #80: the MagicDNS name, `null` when `tailscale` reports none.
            if kind == .tailscale { entry["dns_name"] = .optional(input.tailscaleDNSName) }
            return .object(entry)
        }
        return [
            "api": ["enabled": .bool(input.enabled), "state": .string(state),
                    "address": ready && !input.address.isEmpty ? .string(input.address) : .null,
                    "error": error],
            "port": .int(input.port),
            "require_key_local": .bool(input.requireLocalKey),
            "loopback": ["open": .bool(ready)],
            "lan": remote(.lan, on: input.scope.lan),
            "tailscale": remote(.tailscale, on: input.scope.tailscale),
            "keys": ["active": .int(usable), "total": .int(input.keys.count)],
            "server": input.server.json,
            "devices": devicesJSON(input.keys, now: input.now),
            "pairing": pairingStatusJSON(input.pairing),
            "discovery": .string(input.discovery.rawValue),
        ]
    }

    /// `network status` → `pairing` (#96): who the waiting code is for and
    /// until when, `null` when none waits. Never the code.
    static func pairingStatusJSON(_ pending: PairingWindow.Pending?) -> JSONValue {
        guard let pending else { return .null }
        return ["client": .string(pending.client), "expires_at": ControlTime.string(pending.expiresAt),
                "replaces": .bool(pending.replace)]
    }

    /// `pairing.open`'s result: the code once, the link, and where the device
    /// reaches this server (the networks whose switch is on, Local network first).
    static func pairingOpenedJSON(code: String, pending: PairingWindow.Pending, input: NetworkStatusInput) -> JSONValue {
        let reachable = input.interfaceAddresses.filter {
            ($0.kind == .lan && input.scope.lan) || ($0.kind == .tailscale && input.scope.tailscale)
        }
        let ordered = reachable.filter { $0.kind == .lan } + reachable.filter { $0.kind == .tailscale }
        return ["pairing": [
            "client": .string(pending.client),
            "code": .string(code),
            "link": .string(PairingLink.make(code: code, server: input.server, port: input.port, addresses: ordered)),
            "expires_at": ControlTime.string(pending.expiresAt),
            "replaces": .bool(pending.replace),
            "server": input.server.json,
            "port": .int(input.port),
            "addresses": .array(ordered.map { ["network": .string($0.kind.rawValue), "address": .string($0.address)] }),
        ]]
    }

    // MARK: - GET /server/info (issue #80)

    /// `GET /server/info` for an authenticated caller: who this server is,
    /// every Local network and Tailscale address it has (closed ones too,
    /// with `open: false` and the `reason`; container bridges never), the
    /// models it offers and the calling key. Never a secret or a client IP.
    static func serverInfoJSON(_ input: NetworkStatusInput, offers: ServerOffers, caller: APICaller) -> JSONValue {
        var addresses: [JSONValue] = []
        for kind in [ClientNetworkKind.lan, .tailscale] {
            let open = remoteOpen(kind, input)
            for entry in input.interfaceAddresses where entry.kind == kind {
                var address: [String: JSONValue] = ["network": .string(kind.rawValue),
                                                    "address": .string(entry.address), "open": .bool(open)]
                if !open { address["reason"] = .string(remoteReason(kind, input)) }
                if kind == .tailscale, let name = input.tailscaleDNSName { address["dns_name"] = .string(name) }
                addresses.append(.object(address))
            }
        }
        var key: JSONValue = .null
        if case .key(let id, let name, let scopes) = caller {
            let stored = input.keys.first { $0.id == id }
            key = ["name": .string(stored?.name ?? name),
                   "scopes": .array((stored?.scopes ?? scopes.sorted()).map { .string($0.rawValue) }),
                   "expires_at": ControlTime.string(stored?.expiresAt)]
        }
        return [
            "id": .optional(input.server.id),
            "name": .optional(input.server.name),
            "platform": .string(input.server.platform),
            "version": .optional(input.server.version),
            "port": .int(input.port),
            "addresses": .array(addresses),
            "models": offers.json,
            "key": key,
        ]
    }

    /// Access-log entries as the `network.access_log` reply. Pure, any thread.
    static func accessLogJSON(_ entries: [ServerAccessEntry]) -> JSONValue {
        ["entries": .array(entries.map { entry in
            [
                "time": .string(entry.time),
                "client_ip": .string(entry.clientIP),
                "network": .string(entry.networkKind),
                "method": .string(entry.method),
                "route": .string(entry.route),
                "status": .int(entry.status),
                "duration_ms": .int(entry.durationMS),
                "key": .optional(entry.keyName),
                "auth": .optional(entry.auth),
            ]
        })]
    }
}

/// This Mac's own Local network and Tailscale addresses, for `network.status`
/// ("where other devices reach the API"). Only addresses `ClientNetworkKind`
/// classifies as LAN or Tailscale are listed; loopback, public and IPv6
/// link-local addresses (unusable without an interface name) are left out,
/// and so are container and VM bridges such as `docker0` (#89).
enum NetworkInterfaces {
    /// One address of one interface that is up and not loopback.
    struct Entry: Equatable {
        let interface: String
        let address: String
        let subnet: InterfaceSubnet?
    }

    static func addresses() -> [(address: String, kind: ClientNetworkKind)] {
        classify(interfaces: entries())
    }

    /// The listener's peer classifier: `ClientNetworkKind.classify`, except
    /// that a peer inside a container bridge's subnet is not a LAN client.
    /// Read per connection, so bridges that come and go are followed.
    static func classifyPeer(_ address: String) -> ClientNetworkKind? {
        ClientNetworkKind.classify(address, excluding: containerSubnets(entries()))
    }

    static func entries() -> [Entry] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [Entry] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0,
                  let address = entry.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let name = String(cString: entry.pointee.ifa_name)
            // Only container bridges' subnets are ever used (to exclude their
            // peers), so only their netmasks are read.
            var subnet: InterfaceSubnet?
            if ContainerBridges.isContainerBridge(name), let mask = entry.pointee.ifa_netmask {
                subnet = InterfaceSubnet(address: addressBytes(address, family: family),
                                         mask: addressBytes(mask, family: family))
            }
            found.append(Entry(interface: name, address: String(cString: host), subnet: subnet))
        }
        return found
    }

    private static func addressBytes(_ pointer: UnsafeMutablePointer<sockaddr>, family: Int32) -> [UInt8] {
        if family == AF_INET {
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var raw = $0.pointee.sin_addr
                return withUnsafeBytes(of: &raw) { Array($0) }
            }
        }
        return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
            var raw = $0.pointee.sin6_addr
            return withUnsafeBytes(of: &raw) { Array($0) }
        }
    }

    /// Pure part, tested: the subnets of container and VM bridges.
    static func containerSubnets(_ entries: [Entry]) -> [InterfaceSubnet] {
        entries.filter { ContainerBridges.isContainerBridge($0.interface) }.compactMap(\.subnet)
    }

    /// Pure part, tested: drop container and VM bridges, then keep LAN and
    /// Tailscale addresses.
    static func classify(interfaces entries: [Entry]) -> [(address: String, kind: ClientNetworkKind)] {
        classify(entries.filter { !ContainerBridges.isContainerBridge($0.interface) }.map(\.address))
    }

    /// Pure part, tested: keep LAN and Tailscale addresses, drop the rest.
    static func classify(_ raw: [String]) -> [(address: String, kind: ClientNetworkKind)] {
        var seen = Set<String>()
        var out: [(address: String, kind: ClientNetworkKind)] = []
        for address in raw {
            let bare = String(address.split(separator: "%", maxSplits: 1).first ?? "")
            guard !bare.lowercased().hasPrefix("fe8"), !bare.lowercased().hasPrefix("fe9"),
                  !bare.lowercased().hasPrefix("fea"), !bare.lowercased().hasPrefix("feb"),
                  let kind = ClientNetworkKind.classify(bare), kind != .loopback,
                  seen.insert(bare).inserted else { continue }
            out.append((bare, kind))
        }
        return out.sorted { ($0.kind.rawValue, $0.address) < ($1.kind.rawValue, $1.address) }
    }
}

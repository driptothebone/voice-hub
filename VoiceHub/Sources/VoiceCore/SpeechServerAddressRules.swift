import Foundation

// The learn, merge and dedupe rules of one server with several addresses
// (issue #80, design §1–2). Pure: each changes a `SpeechServerSettings`
// value or throws and leaves it as it was. Saving the result is one write
// (`SpeechServerSettingsStore.commit`), so a binding's server ID, addresses
// and key name are saved together or not at all. Probing a server is not
// here (#80 PR 3): every rule that binds or learns takes a
// `VerifiedServerIdentity`, which only the binding steps make, so a
// `/health` or Bonjour ID alone never binds an entry or merges an address.

extension SpeechServerSettings {
    /// The entry already bound to `serverID`, for the "Already added" hint
    /// of a server seen through `/health` or Bonjour. A hint only: nothing
    /// is bound, merged or saved from it.
    func entry(boundTo serverID: String) -> SpeechServer? {
        guard let id = ServerInfoReport.canonicalID(serverID) else { return nil }
        return servers.first { $0.serverID == id }
    }

    /// Binding step 4 (design §2): an unbound entry becomes bound to the
    /// verified server and learns its addresses and key name, all in this
    /// one change. An entry bound to the same server just learns. Refused,
    /// with nothing changed: an entry bound to another server
    /// (`otherDevice`: a bound ID is never changed by a check), another
    /// entry bound to this server (`sameServer`), a damaged entry.
    mutating func bind(_ id: String, _ verified: VerifiedServerIdentity) throws {
        let index = try editableIndex(id)
        var entry = servers[index]
        if let bound = entry.serverID {
            guard bound == verified.serverID else { throw ServerBindingError.otherDevice }
        } else if let other = servers.first(where: { $0.id != id && $0.serverID == verified.serverID }) {
            throw ServerBindingError.sameServer(entryID: other.id)
        }
        entry.serverID = verified.serverID
        entry.learn(verified)
        servers[index] = entry
    }

    /// A good check of a bound entry (Test, a good path round): its
    /// `source: server` addresses become exactly what the server reports
    /// now; typed and found addresses stay. An unbound entry learns nothing
    /// (`unbound`), and an entry bound to another server nothing either.
    mutating func learn(_ id: String, _ verified: VerifiedServerIdentity) throws {
        let index = try editableIndex(id)
        guard let bound = servers[index].serverID else { throw ServerBindingError.unbound }
        guard bound == verified.serverID else { throw ServerBindingError.otherDevice }
        servers[index].learn(verified)
    }

    /// "Same server, one entry" (design §1): an address reached through Add
    /// (typed or found) joins the entry bound to the server it leads to,
    /// once that entry's key passed the binding steps there (`verified`).
    /// No second entry is made. Also learns what the server reports.
    mutating func join(address raw: String, source: ServerAddressSource, dnsName: String? = nil,
                       to id: String, _ verified: VerifiedServerIdentity) throws {
        guard source != .server else { throw ServerBindingError.invalidAddress }
        let index = try editableIndex(id)
        var entry = servers[index]
        guard let bound = entry.serverID else { throw ServerBindingError.unbound }
        guard bound == verified.serverID else { throw ServerBindingError.otherDevice }
        guard let host = ServerAddress.normalizedHost(raw), ClientNetworkKind.classify(host) != .loopback else {
            throw ServerBindingError.invalidAddress
        }
        let network = ServerNetwork.classify(host)
        var name: String?
        if let dnsName {
            guard network == .tailscale, let clean = ServerAddressRecord.normalizedDNSName(dnsName) else {
                throw ServerBindingError.invalidAddress
            }
            name = clean
        }
        if !entry.addresses.contains(where: { $0.host == host && $0.source == source }) {
            // Learned addresses only fill the room left, so only the others count here.
            guard entry.addresses.filter({ $0.source != .server }).count < SpeechServer.maximumAddresses else {
                throw ServerBindingError.tooManyAddresses
            }
            let record = ServerAddressRecord(host: host, network: network, source: source, dnsName: name)
            if source == .typed {
                let end = entry.addresses.lastIndex { $0.source == .typed }.map { $0 + 1 } ?? 0
                entry.addresses.insert(record, at: end)
            } else {
                entry.addresses.append(record)
            }
        }
        entry.learn(verified)
        servers[index] = entry
    }

    /// A new entry at the end of the list. With `verified` (the binding
    /// steps passed) it is bound in the same change; without, it is an
    /// older server's entry in legacy mode: unbound, its typed address only.
    /// Refused with nothing added: a full list, an id already used, an
    /// entry that comes bound or damaged, or a server another entry is
    /// already bound to (`sameServer`).
    mutating func add(_ server: SpeechServer, verified: VerifiedServerIdentity?) throws {
        guard servers.count < Self.maximumServers else { throw ServerBindingError.tooManyServers }
        guard self.server(id: server.id) == nil, !server.isDamaged, server.serverID == nil, server.keyName == nil,
              !server.addresses.contains(where: { $0.source == .server }) else { throw ServerBindingError.unknownEntry }
        servers.append(server)
        guard let verified else { return }
        do {
            try bind(server.id, verified)
        } catch {
            servers.removeLast()
            throw error
        }
    }

    /// The user removes a typed or found address. Learned addresses are
    /// only ever replaced by learning. False when there is no such address.
    @discardableResult
    mutating func removeAddress(_ host: String, source: ServerAddressSource, from id: String) throws -> Bool {
        guard source != .server else { throw ServerBindingError.invalidAddress }
        let index = try editableIndex(id)
        var entry = servers[index]
        let before = entry.addresses.count
        entry.addresses.removeAll { $0.host == host && $0.source == source }
        guard entry.addresses.count != before else { return false }
        entry.pruneLastPath()
        servers[index] = entry
        return true
    }

    /// Remembers that `host` answered on the network `fingerprint`: that
    /// network moves to the front, and the least recently used beyond
    /// `SpeechServer.maximumNetworks` is forgotten. `host` must be one of
    /// the entry's addresses. False when nothing changed (no write needed).
    @discardableResult
    mutating func recordPath(_ id: String, fingerprint: String, host: String) throws -> Bool {
        let index = try editableIndex(id)
        guard ServerNetworkPath.isValidFingerprint(fingerprint) else { throw ServerBindingError.invalidNetwork }
        var entry = servers[index]
        guard entry.addresses.contains(where: { $0.host == host }) else { throw ServerBindingError.invalidAddress }
        let path = ServerNetworkPath(fingerprint: fingerprint, host: host)
        guard entry.lastPath.first != path else { return false }
        entry.lastPath.removeAll { $0.fingerprint == fingerprint }
        entry.lastPath.insert(path, at: 0)
        if entry.lastPath.count > SpeechServer.maximumNetworks {
            entry.lastPath.removeLast(entry.lastPath.count - SpeechServer.maximumNetworks)
        }
        servers[index] = entry
        return true
    }

    /// A known entry that is not damaged.
    private func editableIndex(_ id: String) throws -> Int {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { throw ServerBindingError.unknownEntry }
        guard !servers[index].isDamaged else { throw ServerBindingError.damagedEntry }
        return index
    }
}

extension SpeechServer {
    /// Replaces the `source: server` addresses with `verified`'s; typed ones
    /// come first and stay, found ones stay after the learned ones. Learned
    /// addresses fill only the room left under `maximumAddresses`. A host
    /// both typed and reported is kept once per source, so the typed one
    /// survives the server no longer reporting it. The key name and the
    /// server's own name are updated when reported.
    fileprivate mutating func learn(_ verified: VerifiedServerIdentity) {
        let typed = addresses.filter { $0.source == .typed }
        let found = addresses.filter { $0.source == .found }
        let room = max(0, Self.maximumAddresses - typed.count - found.count)
        addresses = typed + verified.addresses.prefix(room) + found
        if let keyName = verified.keyName { self.keyName = keyName }
        if let name = Self.cleanName(verified.reportedName) { reportedName = name }
        pruneLastPath()
    }

    /// A remembered path whose host is no longer an address is forgotten.
    fileprivate mutating func pruneLastPath() {
        let hosts = Set(addresses.map(\.host))
        lastPath.removeAll { !hosts.contains($0.host) }
    }
}

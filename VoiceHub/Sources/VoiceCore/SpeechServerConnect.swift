import Foundation

// Speech servers (issue #80 PR 3, design §2 "Binding" and §3 "Connect"):
// adding a server by address with a pasted key, and adding an address to a
// bound server. These are the binding steps run once, for the Add sheet
// (#80 PR 4 shows the outcomes as B5–B7): nothing is saved until they pass,
// and then one write saves the entry (its key first, removed again if the
// list write fails). Foundation only: tested against fake servers.

/// What Connect or "Add an address…" came to. Only `added` creates an
/// entry and `joined` adds an address to one; everything else leaves the
/// saved list and the Keychain as they were.
enum ServerConnectOutcome: Equatable {
    /// A new entry: bound (B6), or an older server's in legacy mode (B6c).
    case added(id: String, bound: Bool)
    /// The address joined the entry already bound to that server (B6b).
    case joined(id: String)
    /// Refused at this address for `reason` (B5). Nothing was saved.
    case refused(ServerPathReason)
    /// Another entry is already bound to this server: nothing bound (§2 step 4).
    case sameServer(entryID: String)
    /// The entry is not bound (an older server): no address can be added to it.
    case unbound
    /// The Keychain or the list could not be written (B7). Nothing was added.
    case notSaved
    /// Not a numeric address, a port out of range, an unusable key, a full list.
    case invalid
}

extension ServerPathReason: Error {}

struct SpeechServerConnect {
    let store: SpeechServerSettingsStore
    let keyStore: ServerKeyStore
    let dial: SpeechServerPaths.Dial
    var makeID: () -> String = SpeechServer.newID

    /// Connect from the Add sheet: `/health` at the address (no key), then
    /// - an `id` already bound in the list: that entry's saved key goes
    ///   through the binding steps here, and the address joins it (S4);
    /// - otherwise the typed key through the Connect probes (`/voices`,
    ///   empty `/stt`), then `/server/info` only if `/health` gave an `id`;
    ///   a confirmed server becomes a bound entry with every address it
    ///   reports, an older one (no `id`, or `/server/info` 404/unreadable)
    ///   an unbound entry with this address alone.
    func add(host raw: String, port: Int, key rawKey: String, name: String = "") -> ServerConnectOutcome {
        guard let endpoint = ServerEndpoint(host: raw, port: port),
              ClientNetworkKind.classify(endpoint.host) != .loopback else { return .invalid }
        let path = Self.path(endpoint.host)
        let health: ServerHealthCandidate
        switch self.health(endpoint, path) {
        case .success(let candidate): health = candidate
        case .failure(let reason): return .refused(reason)
        }
        let settings = store.load()
        if case .candidate(let id) = health, let bound = settings.entry(boundTo: id) {
            return join(endpoint, path, health: health, to: bound)
        }
        guard let key = ServerKeyFormat.normalized(rawKey) else { return .invalid }
        guard settings.servers.count < SpeechServerSettings.maximumServers else { return .invalid }
        switch SpeechServerPaths.keyCheck(dial(endpoint, key, SpeechServerPaths.dialLimits(path))) {
        case .refused(let reason): return .refused(.keyRefused(authReason: reason))
        case .failed(let reason): return .refused(reason)
        case .accepted: break
        }
        var verified: VerifiedServerIdentity?
        if case .candidate = health {
            switch SpeechServerPaths.infoAnswer(dial(endpoint, key, SpeechServerPaths.dialLimits(path))) {
            case .report(let report):
                switch VerifiedServerIdentity.verify(health: health, info: report) {
                case .success(let identity): verified = identity
                case .failure: return .refused(.otherDevice)
                }
            case .missing:
                break // still an older server: saved unbound, in legacy mode
            case .refused, .failed:
                return .refused(.unverified)
            }
        }
        let id = makeID()
        // One operation of the list's owner: the key in a new item, then the
        // entry naming it in one write; nothing is left of a failed Add.
        // Off main: `servers add --key-file` on the control commands' queue
        // (the dials above block too).
        let result = SpeechServerWriter.owner(of: store).perform(keys: keyStore) { tx in
            tx.writeKey(key, for: id, isCancelled: { false }) { settings, item -> ServerConnectOutcome? in
                guard settings.server(id: id) == nil,
                      settings.servers.count < SpeechServerSettings.maximumServers else { return .invalid }
                var entry = SpeechServer(id: id, name: SpeechServer.cleanName(name) ?? "", host: endpoint.host, port: port)
                entry.keyItem = item
                do {
                    try settings.add(entry, verified: verified)
                } catch ServerBindingError.sameServer(let other) {
                    return .sameServer(entryID: other)
                } catch {
                    return .invalid
                }
                return nil
            }
        }
        switch result {
        case .switched: return .added(id: id, bound: verified != nil)
        case .refused(let refusal): return refusal
        case .listNotSaved, .cancelled, .keychainFailed, .keyUnreadable: return .notSaved
        }
    }

    /// "Add an address…" on a bound entry: the address must answer as that
    /// server (`/health` id), accept the entry's own key and confirm it in
    /// `/server/info`. An unbound entry (older server) gets none: nothing
    /// proves another address is the same server.
    func addAddress(host raw: String, to id: String) -> ServerConnectOutcome {
        guard let entry = store.load().server(id: id), !entry.isDamaged else { return .invalid }
        guard entry.serverID != nil else { return .unbound }
        guard let endpoint = ServerEndpoint(host: raw, port: entry.port),
              ClientNetworkKind.classify(endpoint.host) != .loopback else { return .invalid }
        let path = Self.path(endpoint.host)
        switch health(endpoint, path) {
        case .success(let candidate): return join(endpoint, path, health: candidate, to: entry)
        case .failure(let reason): return .refused(reason)
        }
    }

    // MARK: Private

    private static func path(_ host: String) -> ServerPath {
        ServerPath(host: host, step: ServerNetwork.classify(host) == .tailscale ? .tailscale : .localNetwork)
    }

    /// `/health` at the address, without a key: who answers, or why nothing does.
    private func health(_ endpoint: ServerEndpoint, _ path: ServerPath) -> Result<ServerHealthCandidate, ServerPathReason> {
        switch SpeechServerPaths.healthAnswer(dial(endpoint, nil, SpeechServerPaths.dialLimits(path))) {
        case .answered(let candidate): return .success(candidate)
        case .closed(let network): return .failure(.networkClosed(network: network, why: "switch_off"))
        case .blocked: return .failure(.blockedHere)
        case .noAnswer: return .failure(.unreachable)
        }
    }

    /// The binding steps for an address of `entry`'s own server: its `/health`
    /// names that server, the entry's saved key is accepted there and
    /// `/server/info` confirms it. Then the address joins the entry in one write.
    private func join(_ endpoint: ServerEndpoint, _ path: ServerPath, health: ServerHealthCandidate,
                      to entry: SpeechServer) -> ServerConnectOutcome {
        guard let bound = entry.serverID else { return .unbound }
        guard case .candidate(let id) = health else { return .refused(.unverified) }
        // Another device: no key is sent to it.
        guard id == bound else { return .refused(.otherDevice) }
        guard let key = try? keyStore.loadKey(server: entry.keyAccount) else { return .refused(.keyRefused(authReason: "missing_key")) }
        switch SpeechServerPaths.keyCheck(dial(endpoint, key, SpeechServerPaths.dialLimits(path))) {
        case .refused(let reason): return .refused(.keyRefused(authReason: reason))
        case .failed(let reason): return .refused(reason)
        case .accepted: break
        }
        guard case .report(let report) = SpeechServerPaths.infoAnswer(dial(endpoint, key, SpeechServerPaths.dialLimits(path))),
              case .success(let verified) = VerifiedServerIdentity.verify(health: health, info: report) else {
            return .refused(.unverified)
        }
        // One write of the list's owner, on the list as saved now.
        // Off main: the pane's `work` queue or the control commands' queue
        // (the dials above block too).
        let result = SpeechServerWriter.owner(of: store).perform(keys: nil) { tx in
            tx.update { settings in
                guard settings.server(id: entry.id) == entry else { return false } // changed meanwhile
                return (try? settings.join(address: endpoint.host, source: .typed, to: entry.id, verified)) != nil
            }
        }
        switch result {
        case .saved: return .joined(id: entry.id)
        case .declined: return .invalid
        case .notSaved, .cancelled: return .notSaved
        }
    }
}

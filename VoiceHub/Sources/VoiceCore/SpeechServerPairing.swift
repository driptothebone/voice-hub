import Foundation

// Speech servers (#96, design §3): adding a server, or pairing one again,
// with a one-time code instead of a pasted key. The person never sees,
// copies or types a key: the code goes to `POST /pair` once, the key that
// comes back goes straight to the Keychain, and the binding steps (§2) run
// with it exactly as they do for a pasted key. Nothing is saved until they
// pass. Foundation only: tested against fake servers.

/// What pairing with a code came to. Only `added` creates an entry and
/// `pairedAgain` replaces an entry's key; everything else leaves the list
/// and the Keychain as they were.
enum ServerPairOutcome: Equatable {
    /// A new bound entry (B6).
    case added(id: String)
    /// The entry's key was replaced by the new one (Pair again…).
    case pairedAgain(id: String)
    /// The server is already in the list as this entry. Nothing was sent:
    /// ask the person, then pair again with `replacing:` that entry (B4l).
    case alreadyAdded(entryID: String)
    /// The code was wrong; the server's window stays open (B5).
    case wrongCode(triesLeft: Int?)
    /// The code was used or has expired (B5).
    case codeClosed
    /// The server answers but no pairing code is waiting there (B5).
    case notWaiting
    /// An older server without pairing codes: use a key instead (B5).
    case olderServer
    /// The code was sent but no usable key came back, or the key did not
    /// pass the binding steps. The server may hold a key for this Mac that
    /// it never got: `voice-hub --yes pair <name>` replaces it (B5).
    case unfinished
    /// Nothing was sent: no address answered as that server, for `reason`.
    case refused(ServerPathReason)
    /// The key came back but could not be saved (B7). It is held in memory
    /// only, in `pending`, for one more try (`save(_:)`).
    case notSaved(PendingPairing)
    /// Pair again: the Keychain refused to read the entry's saved key, so
    /// nothing was sent and nothing changed (an unreadable key is never
    /// replaced).
    case keyUnreadable
    /// Another entry is already bound to this server: nothing bound.
    case sameServer(entryID: String)
    /// A code of the wrong shape, no usable address, a full list, an entry
    /// that is gone or damaged.
    case invalid
    /// The person cancelled before the code was sent: nothing was sent
    /// anywhere and nothing was saved.
    case cancelled
    /// The person cancelled after the code was used: the server made a key
    /// (named `keyName` when it said so) that this Mac did not keep. A code
    /// that was sent can't be unsent; the key is removed there with
    /// `voice-hub --yes keys revoke <name>`.
    case abandoned(keyName: String?)
}

/// A key a server handed over that the Keychain or the list refused (B7):
/// everything needed to save it again without asking the server, which
/// has already used up the code. Memory only; the key never reaches a
/// description, `dump`, a log or an error.
struct PendingPairing: Equatable, CustomStringConvertible, CustomReflectable {
    let paired: ServerPairedKey
    let verified: VerifiedServerIdentity
    /// The address the code went to, for a new entry's typed address.
    let host: String
    let typedHost: Bool
    let port: Int
    let name: String
    let replacing: String?
    /// The id a new entry gets (kept so a second try makes the same entry).
    let entryID: String

    /// The key's name on the server, for "remove it there" (B7's Cancel).
    var keyName: String? { paired.keyName ?? verified.keyName }

    var description: String { "PendingPairing(\(keyName ?? "unnamed") on \(verified.serverID))" }
    var customMirror: Mirror {
        Mirror(self, children: ["keyName": keyName as Any, "serverID": verified.serverID, "replacing": replacing as Any])
    }
}

extension SpeechServerConnect {
    /// Where to send a code: the addresses to try, in order, and what is
    /// known of the server beforehand.
    struct PairTarget: Equatable {
        /// Numeric addresses; Local network ones are tried first.
        var addresses: [String]
        var port: Int
        /// From a link or a bound entry: the code goes only to an address
        /// whose `/health` `id` is this server's.
        var serverID: String?
        /// The address was typed by the person (it is saved as typed).
        var typed: Bool
    }
}

// Where a code goes, the same for the Add form and `voice-hub servers` (#103).
extension SpeechServerConnect.PairTarget {
    /// A `voicehub://pair` link (B4l): its addresses, and only to its server.
    init(link: ServerPairingLink) {
        self.init(addresses: link.addresses, port: link.port, serverID: link.serverID, typed: false)
    }

    /// Pair again… (C1, C4, C8): the entry's own addresses, and only to its
    /// server when it is bound.
    init(entry: SpeechServer) {
        self.init(addresses: entry.addresses.map(\.host), port: entry.port, serverID: entry.serverID, typed: false)
    }

    /// An address and port as typed (B4), never loopback. `found`: the server
    /// picked under Found on this network at that address; the code then
    /// goes only to its `id`, and the address is not saved as typed.
    static func typed(host: String, port: String, found: FoundServer? = nil) -> Result<Self, ServerFormError> {
        typed(host: host, port: port, serverID: found?.serverID)
    }

    /// `typed` for a server picked under Found on this network, named by its
    /// server ID (`voice-hub servers add … --server-id`, from `servers
    /// found`): the same target as `found:`. `serverID` must already be a
    /// canonical ID (`ServerInfoReport.canonicalID`): pairing takes an ID it
    /// can't read for none and would send the code to whoever answers.
    static func typed(host: String, port: String, serverID: String?) -> Result<Self, ServerFormError> {
        guard let normalized = ServerAddress.normalizedHost(host), ClientNetworkKind.classify(normalized) != .loopback else {
            return .failure(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .missingHost : .invalidHost)
        }
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard portText.allSatisfy(\.isASCII), let number = Int(portText), SpeechServer.portRange.contains(number) else {
            return .failure(.invalidPort)
        }
        return .success(.init(addresses: [normalized], port: number, serverID: serverID, typed: serverID == nil))
    }
}

extension SpeechServerConnect {
    /// Pairs with `code` (B4, B4l, Pair again…):
    /// 1. `/health` at each address in order, with no key, until one answers
    ///    as the server (`target.serverID`, when known) with `pairing: true`.
    ///    No code is sent anywhere else.
    /// 2. A server already in the list, when not `replacing` it: nothing is
    ///    sent (`alreadyAdded`).
    /// 3. `POST /pair` once, then the binding steps with the new key
    ///    (`/voices`, empty `/stt`, `/server/info`).
    /// 4. One operation of the list's owner (`save`): the key in a new item,
    ///    then one write of the list (a new bound entry, or the `replacing`
    ///    entry switched to the new item with what the server reports), then
    ///    the old item deleted.
    ///
    /// `isCancelled` is asked before each address is tried, right before the
    /// code is sent (`cancelled`: nothing was sent), after it was used and
    /// before anything is saved (`abandoned`: the server made a key this Mac
    /// does not keep), and again right before the switch (`abandoned`: the
    /// new item is deleted, nothing else changed). A code that was already
    /// sent can't be unsent. Pair again with a saved key the Keychain can't
    /// read sends nothing (`keyUnreadable`).
    func pair(_ target: PairTarget, code rawCode: String, name: String = "", replacing: String? = nil,
              isCancelled: () -> Bool = { false }) -> ServerPairOutcome {
        guard let codeBytes = PairingWindow.normalized(rawCode), SpeechServer.portRange.contains(target.port) else {
            return .invalid
        }
        let code = String(decoding: codeBytes, as: UTF8.self)
        let settings = store.load()
        var replacedEntry: SpeechServer?
        if let replacing {
            guard let entry = settings.server(id: replacing), !entry.isDamaged else { return .invalid }
            // The saved key must be readable before the code is used up: an
            // unreadable item is never replaced.
            do { _ = try keyStore.loadKey(server: entry.keyAccount) } catch { return .keyUnreadable }
            replacedEntry = entry
        } else if settings.servers.count >= SpeechServerSettings.maximumServers {
            return .invalid
        }
        let expected = target.serverID.flatMap(ServerInfoReport.canonicalID) ?? replacedEntry?.serverID

        // 1. Who answers, without a key.
        let ordered = Self.pairOrder(target.addresses)
        guard !ordered.isEmpty else { return .invalid }
        var misses: [ServerPathReason] = []
        var found: (endpoint: ServerEndpoint, path: ServerPath, id: String)?
        for host in ordered {
            if isCancelled() { return .cancelled }
            guard let endpoint = ServerEndpoint(host: host, port: target.port) else { continue }
            let path = Self.pairPath(host)
            let health: ServerHealth
            do {
                health = try dial(endpoint, nil, SpeechServerPaths.dialLimits(path)).health()
            } catch SpeechServerError.networkClosed(let network) {
                misses.append(.networkClosed(network: network == "tailscale" ? .tailscale : .lan, why: "switch_off"))
                continue
            } catch SpeechServerError.blockedOnThisMac {
                misses.append(.blockedHere)
                continue
            } catch {
                misses.append(.unreachable)
                continue
            }
            guard let id = health.id else {
                // An older server: it has no pairing codes. Never sent a code.
                if expected == nil { return .olderServer }
                misses.append(.unverified)
                continue
            }
            if let expected, id != expected {
                misses.append(.otherDevice) // another device: no code is sent to it
                continue
            }
            guard health.pairing == true else {
                // The right server, but no code waits there (or it predates
                // pairing codes and reports no `pairing`).
                return health.pairing == nil ? .olderServer : .notWaiting
            }
            found = (endpoint, path, id)
            break
        }
        // Cancelled while an address was being asked: the code is not sent.
        if isCancelled() { return .cancelled }
        guard let found else { return .refused(Self.mainReason(misses)) }

        // 2. Already in the list: ask before the code is used.
        if let bound = settings.entry(boundTo: found.id), bound.id != replacing {
            return replacing == nil ? .alreadyAdded(entryID: bound.id) : .sameServer(entryID: bound.id)
        }

        // 3. The code, once; then the binding steps with the key it gave.
        let paired: ServerPairedKey
        switch dial(found.endpoint, nil, SpeechServerPaths.dialLimits(found.path)).pair(code: code) {
        case .paired(let key): paired = key
        case .wrongCode(let left): return .wrongCode(triesLeft: left)
        case .closed: return .codeClosed
        case .notOffered: return .olderServer
        case .networkClosed(let network):
            return .refused(.networkClosed(network: network == "tailscale" ? .tailscale : .lan, why: "switch_off"))
        case .notSent(let error): return .refused(error == .blockedOnThisMac ? .blockedHere : .unreachable)
        case .lost: return .unfinished
        }
        if let reported = paired.serverID, reported != found.id { return .unfinished }
        // The code is used: cancelling now can only leave its key unkept.
        if isCancelled() { return .abandoned(keyName: paired.keyName) }
        let keyed = { self.dial(found.endpoint, paired.key, SpeechServerPaths.dialLimits(found.path)) }
        guard SpeechServerPaths.keyCheck(keyed()) == .accepted,
              case .report(let report) = SpeechServerPaths.infoAnswer(keyed()),
              case .success(let verified) = VerifiedServerIdentity.verify(health: .candidate(found.id), info: report) else {
            return .unfinished
        }

        // 4. Save.
        let pending = PendingPairing(paired: paired, verified: verified, host: found.endpoint.host, typedHost: target.typed,
                                     port: target.port, name: SpeechServer.cleanName(name) ?? "", replacing: replacing,
                                     entryID: replacing ?? makeID())
        return save(pending, isCancelled: isCancelled)
    }

    /// Saves a key `pair` got (again, after `notSaved`): no request is sent.
    ///
    /// One operation of the list's owner (`SpeechServerWriter`), so nothing
    /// else writes the list or a key meanwhile: write-new, switch,
    /// delete-old (`Transaction.writeKey`). The key goes to a new item; the
    /// list, as it is saved now, is switched to it in one write (a new
    /// bound entry, or the `replacing` entry with its new item and what the
    /// server reports); only then is the entry's old item deleted. A new
    /// entry never replaces another one, and an entry removed meanwhile is
    /// not brought back. Cancelled before the switch, or a write that does
    /// not take: the new item is deleted again, the old key and the list are
    /// as they were.
    func save(_ pending: PendingPairing, isCancelled: () -> Bool = { false }) -> ServerPairOutcome {
        // The person cancelled: nothing is saved; the key is named for removal.
        if isCancelled() { return .abandoned(keyName: pending.keyName) }
        // Off main: the pane's `work` queue or the control commands' queue.
        return SpeechServerWriter.owner(of: store).perform(keys: keyStore) { tx in
            if let replacing = pending.replacing {
                return saveReplacement(pending, replacing: replacing, isCancelled: isCancelled, in: tx)
            }
            return saveNewEntry(pending, isCancelled: isCancelled, in: tx)
        }
    }

    /// The new key in a new item of `replacing`, and the binding when the
    /// entry has none yet (an older server's entry), in the switch's one
    /// write; the speech servers are selected in it too. Binding is not
    /// optional: without it the entry stays unbound next to a key the server
    /// only knows for this Mac.
    private func saveReplacement(_ pending: PendingPairing, replacing: String, isCancelled: () -> Bool,
                                 in tx: SpeechServerWriter.Transaction) -> ServerPairOutcome {
        let result = tx.writeKey(pending.paired.key, for: replacing, isCancelled: isCancelled) { settings, item -> ServerPairOutcome? in
            // Removed meanwhile: it is not brought back, and no key is
            // written for it. The server made a key this Mac does not keep.
            guard let entry = settings.server(id: replacing) else { return .unfinished }
            guard !entry.isDamaged else { return .invalid }
            do {
                if entry.serverID == nil {
                    try settings.bind(replacing, pending.verified)
                } else {
                    try settings.learn(replacing, pending.verified)
                }
            } catch ServerBindingError.sameServer(let other) {
                return .sameServer(entryID: other)
            } catch {
                return .invalid
            }
            guard var bound = settings.server(id: replacing) else { return .invalid }
            bound.keyItem = item
            // The key's name travels with its item, in this same write: what
            // the server's `/server/info` said for the new key, or unknown.
            // Never the replaced key's name (learning keeps a saved name the
            // server does not report).
            bound.keyName = pending.verified.keyName
            settings.upsert(bound)
            settings.location = .servers
            return nil
        }
        switch result {
        case .switched: return .pairedAgain(id: replacing)
        case .refused(let refusal): return refusal
        case .cancelled: return .abandoned(keyName: pending.keyName)
        case .listNotSaved, .keychainFailed, .keyUnreadable: return .notSaved(pending)
        }
    }

    /// A new bound entry with its key in a new item, added to the list as
    /// saved now (the speech servers are selected in the same write).
    private func saveNewEntry(_ pending: PendingPairing, isCancelled: () -> Bool,
                              in tx: SpeechServerWriter.Transaction) -> ServerPairOutcome {
        // A typed address stays as typed. From a link, the server's own list
        // is enough, unless it doesn't report the address that worked.
        let keepHost = pending.typedHost || !pending.verified.addresses.contains { $0.host == pending.host }
        if tx.load().server(id: pending.entryID) != nil { return .invalid }
        let result = tx.writeKey(pending.paired.key, for: pending.entryID, isCancelled: isCancelled) { settings, item -> ServerPairOutcome? in
            guard settings.server(id: pending.entryID) == nil else { return .invalid }
            guard settings.servers.count < SpeechServerSettings.maximumServers else { return .invalid }
            if let bound = settings.entry(boundTo: pending.verified.serverID) { return .sameServer(entryID: bound.id) }
            var entry = SpeechServer(id: pending.entryID, name: pending.name, host: keepHost ? pending.host : "",
                                     port: pending.port)
            entry.keyItem = item
            do {
                try settings.add(entry, verified: pending.verified)
            } catch ServerBindingError.sameServer(let other) {
                return .sameServer(entryID: other)
            } catch {
                return .invalid
            }
            settings.location = .servers
            return nil
        }
        switch result {
        case .switched: return .added(id: pending.entryID)
        case .refused(let refusal): return refusal
        case .cancelled: return .abandoned(keyName: pending.keyName)
        case .listNotSaved, .keychainFailed, .keyUnreadable: return .notSaved(pending)
        }
    }

    // MARK: Private

    /// Local network addresses first, then Tailscale; each once, numeric,
    /// never loopback.
    static func pairOrder(_ raw: [String]) -> [String] {
        var lan: [String] = []
        var tailscale: [String] = []
        for value in raw {
            guard let host = ServerAddress.normalizedHost(value), ClientNetworkKind.classify(host) != .loopback,
                  !lan.contains(host), !tailscale.contains(host) else { continue }
            if ServerNetwork.classify(host) == .tailscale { tailscale.append(host) } else { lan.append(host) }
        }
        return lan + tailscale
    }

    private static func pairPath(_ host: String) -> ServerPath {
        ServerPath(host: host, step: ServerNetwork.classify(host) == .tailscale ? .tailscale : .localNetwork)
    }

    /// The reason that helps most: a switch that is off has a fix, another
    /// device says the address is wrong, else nothing answered.
    private static func mainReason(_ misses: [ServerPathReason]) -> ServerPathReason {
        if let closed = misses.first(where: { if case .networkClosed = $0 { return true }; return false }) { return closed }
        if misses.contains(.otherDevice) { return .otherDevice }
        if misses.contains(.unverified) { return .unverified }
        if misses.contains(.blockedHere) { return .blockedHere }
        return .unreachable
    }
}

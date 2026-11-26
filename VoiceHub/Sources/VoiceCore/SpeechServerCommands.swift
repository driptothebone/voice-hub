import Foundation
import VoiceHubControl
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// `voice-hub servers …` (#103): Settings → Models → Speech servers from the
/// command line. Every command runs the code the pane runs: the list edits
/// (`SpeechServerEdits`), pairing with a code or link
/// (`SpeechServerConnect.pair`, `PairTarget`), adding an address
/// (`SpeechServerConnect.addAddress`), the check (`SpeechServersModel.probe`)
/// and the found-on-this-network rows (`SpeechServersModel.foundRows`).
///
/// Blocking: call it off the main thread (the control commands use a
/// background queue). Every write is an operation of the list's one owner
/// (`SpeechServerWriter.perform`), the same one the pane enqueues to, so a
/// command and the pane never write at the same time. Results never hold a
/// key, a code or a link; a key is read from the Keychain only to hand it to
/// a server, as the pane does.
struct SpeechServerCommands {
    let store: SpeechServerSettingsStore
    let keyStore: ServerKeyStore
    var dial: SpeechServerPaths.Dial = SpeechServerPaths.clientDial
    /// This Mac's network, for the path round of a server's check.
    var environment: () -> SpeechServerPaths.Environment = { .init(fingerprint: nil, hasTailscale: true) }
    /// The path round `check` runs (#116): the router's own on the Mac
    /// (`live()`); nil: one over `store` with `dial` and `environment`.
    var paths: SpeechServerPaths?
    var makeService: (ServerEndpoint, String) -> SpeechServerService = { SpeechServerClient(endpoint: $0, key: $1) }
    /// Bonjour (`ServerBrowser` on the Mac); nil where there is none.
    var makeBrowser: (() -> ServerBrowsing)?
    var forgetCounts: (String) -> Void = { _ in }
    /// This Mac's name for `voice-hub --yes pair <name>` (key-name safe).
    var thisMacName = ThisMacPairingName.fallback
    var makeID: () -> String = SpeechServer.newID

    var edits: SpeechServerEdits { SpeechServerEdits(forgetCounts: forgetCounts) }
    var connect: SpeechServerConnect { SpeechServerConnect(store: store, keyStore: keyStore, dial: dial, makeID: makeID) }

    /// Runs `operation` as one operation of the list's owner and waits for it.
    private func write<T>(_ operation: (SpeechServerWriter.Transaction) -> T) -> T {
        // Off main: the control commands' queue (`ServersControlCommands.work`).
        SpeechServerWriter.owner(of: store).perform(keys: keyStore, operation)
    }

    static let defaultFoundSeconds = 3
    static let foundSecondsRange = 1...30

    // MARK: list, found

    /// `servers.list`: the engine choice and every server in order, each with
    /// its addresses, whether this Mac has its key (never the key) and its
    /// resting light (`servers check` asks the server).
    func list() -> JSONValue {
        let unreadable = store.savedListUnreadable
        let settings = store.load()
        let servers = unreadable ? [] : settings.servers
        return [
            "speech_engine": .string(settings.location.rawValue),
            "list_unreadable": .bool(unreadable),
            "maximum": .int(SpeechServerSettings.maximumServers),
            "servers": .array(servers.enumerated().map { index, server in
                serverJSON(server, position: index + 1)
            }),
        ]
    }

    /// `servers.found`: looks on this network for `seconds` (Found on this
    /// network in the Add form). Being found grants nothing: the code still
    /// goes only to the server whose `/health` `id` matches.
    func found(seconds: Int) throws -> JSONValue {
        guard Self.foundSecondsRange.contains(seconds) else {
            throw ControlError(.invalidArgument, "seconds must be a whole number from 1 to 30.")
        }
        guard let makeBrowser else {
            throw ControlError(.unavailable, "This build can't look for speech servers on the network (no Bonjour).")
        }
        let browser = makeBrowser()
        let lock = NSLock()
        var latest: (servers: [FoundServer], state: ServerBrowseState) = ([], .looking)
        let refused = DispatchSemaphore(value: 0)
        browser.start { servers, state in
            lock.lock()
            latest = (servers, state)
            lock.unlock()
            if state == .denied || state == .failed { refused.signal() }
        }
        _ = refused.wait(timeout: .now() + .seconds(seconds))
        browser.stop()
        lock.lock()
        let (servers, state) = latest
        lock.unlock()
        switch state {
        case .denied:
            throw ControlError(.needsHuman, "macOS doesn't let Voice Hub look on the local network.",
                               hint: "Allow it in System Settings → Privacy & Security → Local Network, or add the server by its address: voice-hub --yes servers add <ip> --code -")
        case .failed:
            throw ControlError(.failed, "Looking on the local network failed.",
                               hint: "Add the server by its address: voice-hub --yes servers add <ip> --code -")
        case .looking, .ready:
            break
        }
        let settings = store.load()
        return [
            "seconds": .int(seconds),
            "state": .string(state == .ready ? "ready" : "looking"),
            "servers": .array(SpeechServersModel.foundRows(servers, in: settings).map { row in
                [
                    "server_id": .string(row.server.serverID),
                    "name": .string(row.server.name),
                    "platform": .optional(row.server.platform),
                    "pairing": .bool(row.server.pairing),
                    "host": .optional(row.server.host),
                    "port": row.server.port.map(JSONValue.int) ?? .null,
                    "added": row.addedID.map(JSONValue.string) ?? .null,
                ]
            }),
        ]
    }

    // MARK: add, pair again

    /// `servers.add` with a pairing code (B4): `host`, `port` (default 8788).
    /// `serverID`: the server picked from `servers found` at that address
    /// (`--server-id`): the code then goes only to the server whose `/health`
    /// `id` is that one, as the pane does for a found server (and the
    /// address is not saved as typed). Without it, whoever answers at the
    /// typed address gets the code, as when the address is typed in the pane.
    func add(host: String, port: Int?, code: String, name: String, serverID: String? = nil,
             isCancelled: () -> Bool) throws -> JSONValue {
        let settings = try readable()
        try roomForOneMore(settings)
        let cleanName = try checkedName(name)
        var expected: String?
        if let serverID {
            // An ID that can't be read would mean "any server": refused instead.
            guard let canonical = ServerInfoReport.canonicalID(serverID) else {
                throw ControlError(.invalidArgument, "That isn't a server id: use the server_id that voice-hub servers found shows. Nothing was sent.",
                                   hint: "voice-hub servers found")
            }
            expected = canonical
        }
        let target: SpeechServerConnect.PairTarget
        switch SpeechServerConnect.PairTarget.typed(host: host, port: String(port ?? SpeechServer.defaultPort), serverID: expected) {
        case .failure(let error): throw Self.formError(error)
        case .success(let value): target = value
        }
        try checkCode(code)
        let outcome = connect.pair(target, code: code, name: cleanName, isCancelled: isCancelled)
        return try finish(outcome, server: target.addresses[0], address: target.addresses[0], keyName: thisMacName)
    }

    /// `servers.add` with a `voicehub://pair` link (B4l): the code goes only
    /// to the server the link names.
    func add(link raw: String, name: String, isCancelled: () -> Bool) throws -> JSONValue {
        let settings = try readable()
        try roomForOneMore(settings)
        let cleanName = try checkedName(name)
        guard let link = ServerPairingLink.parse(raw) else {
            // Never repeats the link: it holds the code.
            throw ControlError(.invalidArgument, "That link can't be used. Nothing was sent.",
                               hint: "On the server run voice-hub --yes pair \(thisMacName) again and use the new link, or add it with its address and code.")
        }
        let outcome = connect.pair(.init(link: link), code: link.code, name: cleanName, isCancelled: isCancelled)
        let label = link.name ?? link.addresses.first ?? "the server"
        return try finish(outcome, server: label, address: link.addresses.first ?? label, keyName: thisMacName)
    }

    /// `servers.add` with a key made by `voice-hub --yes keys create` on the
    /// server (Use a key instead…, B4k). Saved as the pane saves it, then checked.
    /// `isCancelled` is asked before anything is written and right before
    /// the switch: a cancelled add leaves no key and no entry.
    func add(host: String, port: Int?, key: String, name: String, isCancelled: () -> Bool = { false }) throws -> JSONValue {
        let settings = try readable()
        try roomForOneMore(settings)
        _ = try checkedName(name)
        let form = ServerForm(name: name, host: host, port: String(port ?? SpeechServer.defaultPort), key: key)
        let edits = edits
        let server = try keyResult(write { edits.save(form, editing: nil, hasSavedKey: false, isCancelled: isCancelled, in: $0) },
                                   server: nil)
        return try checked(server.id, outcome: "added")
    }

    /// `servers.pair_again` with a code (Pair again…): the new key goes to a
    /// new item of the entry, which the list is then switched to; the code
    /// goes only to that server. A saved key the Keychain can't read sends
    /// nothing.
    func pairAgain(_ reference: String, code: String, isCancelled: () -> Bool) throws -> JSONValue {
        let entry = try usable(try resolve(reference, in: try readable()))
        try checkCode(code)
        try keyReadable(entry)
        let outcome = connect.pair(.init(entry: entry), code: code, name: entry.name, replacing: entry.id,
                                   isCancelled: isCancelled)
        let address = entry.addresses.first?.host ?? entry.host
        return try finish(outcome, server: entry.displayName, address: address, keyName: keyName(entry))
    }

    /// `servers.pair_again` with a key (Edit → Key): name, address and port
    /// stay. Only the key changes (`SpeechServerEdits.replaceKey`): the
    /// entry as saved now is switched to the new item, so a server removed
    /// before this command's turn stays removed. Cancelled before the
    /// switch, or a list that does not take it: nothing changed.
    func pairAgain(_ reference: String, key: String, isCancelled: () -> Bool = { false }) throws -> JSONValue {
        let entry = try usable(try resolve(reference, in: try readable()))
        try keyReadable(entry)
        let edits = edits
        let server = try keyResult(write { edits.replaceKey(entry.id, with: key, isCancelled: isCancelled, in: $0) },
                                   server: entry)
        return try checked(server.id, outcome: "paired_again")
    }

    // MARK: rename, move, addresses

    /// `servers.rename` (D): "" goes back to the server's own name.
    func rename(_ reference: String, to name: String) throws -> JSONValue {
        let entry = try resolve(reference, in: try readable())
        let edits = edits
        switch write({ edits.rename(entry.id, to: name, in: $0) }) {
        case .renamed(_, let duplicate):
            var result = try serverResult(entry.id)
            result["duplicate_of"] = duplicate.map(JSONValue.string) ?? .null
            return .object(result)
        case .tooLong:
            throw ControlError(.invalidArgument, "Too long: at most \(SpeechServer.maximumNameLength) characters.")
        case .gone:
            throw ControlError(.notFound, "\(entry.displayName) is gone or damaged. Nothing was changed.", hint: "voice-hub servers list")
        case .notSaved(let old):
            throw ControlError(.failed, "Couldn't save the name. It stays \(old).")
        }
    }

    /// `servers.move`: one place up (asked sooner) or down.
    func move(_ reference: String, up: Bool) throws -> JSONValue {
        let settings = try readable()
        let entry = try resolve(reference, in: settings)
        let index = settings.servers.firstIndex { $0.id == entry.id } ?? 0
        let atEnd = up ? index == 0 : index == settings.servers.count - 1
        if !atEnd {
            let edits = edits
            guard write({ edits.move(entry.id, by: up ? -1 : 1, in: $0) }).saved else {
                throw ControlError(.failed, "Couldn't save the new order. Nothing was changed.")
            }
        }
        var result = try serverResult(entry.id)
        result["moved"] = .bool(!atEnd)
        return .object(result)
    }

    /// `servers.address_add` (C1 Add an address…): the address must answer as
    /// this server and accept its key before it is saved.
    func addAddress(_ reference: String, host raw: String) throws -> JSONValue {
        let entry = try usable(try resolve(reference, in: try readable()))
        guard entry.serverID != nil else {
            throw ControlError(.failed, "Voice Hub on \(entry.displayName) doesn't report its addresses yet, so no other address can be added. Nothing was changed.",
                               hint: "Update Voice Hub there, then pair again: voice-hub --yes servers pair-again \(entry.id) --code -")
        }
        let host = try numericHost(raw)
        switch connect.addAddress(host: host, to: entry.id) {
        case .joined:
            return .object(try serverResult(entry.id))
        case .refused(let reason):
            throw ControlError(.failed, SpeechServersModel.refusalWords(reason, server: entry.displayName, address: host),
                               details: ["outcome": "refused", "reason": .string(reason.code)])
        case .notSaved:
            throw ControlError(.failed, "Couldn't save the address. Nothing was changed.")
        case .unbound:
            throw ControlError(.failed, "Voice Hub on \(entry.displayName) doesn't report its addresses yet, so no other address can be added. Nothing was changed.")
        case .sameServer, .added, .invalid:
            throw ControlError(.invalidArgument, "Use the numeric IP address, like 100.64.0.7. Names don't work.")
        }
    }

    /// `servers.address_remove` (C1 [Remove]): only a typed address, never the last one.
    func removeAddress(_ reference: String, host raw: String) throws -> JSONValue {
        let entry = try resolve(reference, in: try readable())
        let host = try numericHost(raw)
        let edits = edits
        switch write({ edits.removeTypedAddress(host, from: entry.id, in: $0) }) {
        case .removed:
            return .object(try serverResult(entry.id))
        case .lastAddress:
            throw ControlError(.invalidArgument, "\(host) is the last address of \(entry.displayName): without it the server can't be reached. Nothing was changed.",
                               hint: "To stop using the server, remove it: voice-hub --yes servers remove \(entry.id)")
        case .notTyped:
            throw ControlError(.notFound, "\(entry.displayName) has no typed address \(host). Addresses from the server or found on the network are replaced by learning, not removed by hand.",
                               hint: "voice-hub servers list")
        case .gone:
            throw ControlError(.notFound, "\(entry.displayName) is gone. Nothing was changed.", hint: "voice-hub servers list")
        case .notSaved:
            throw ControlError(.failed, "Couldn't remove the address. Nothing was changed.")
        }
    }

    // MARK: remove, keys, reset

    /// `servers.remove`: the server, then its key. The list stops naming the
    /// key's item first; when the Keychain then refuses the delete, the
    /// server is still removed and the item, which nothing uses, is deleted
    /// at the next change (`key_deleted: false`).
    ///
    /// The reply is made only from what the removal itself did
    /// (`SpeechServerEdits.KeyRemovalRecord`, put together by the list's
    /// owner): the entry as removed, its key's name at that moment, and
    /// whether any item recorded for it may still hold the key. `reference`
    /// only says which server; an edit queued before this removal (a new
    /// key, say) may have changed it by the time the removal runs.
    func remove(_ reference: String) throws -> JSONValue {
        let entry = try resolve(reference, in: try readable())
        let edits = edits
        switch write({ edits.remove(entry.id, in: $0) }) {
        case .notSaved:
            throw ControlError(.failed, "Couldn't save the list, so \(entry.displayName) was not removed. Nothing was changed.",
                               hint: "Run it again: voice-hub --yes servers remove \(entry.id)")
        case .gone:
            throw ControlError(.notFound, "\(entry.displayName) is no longer in the list. Nothing was changed.", hint: "voice-hub servers list")
        case .removed(_, let record):
            return [
                "removed": serverJSON(record.entry, position: record.position, hasKey: false),
                // null: the key's name on the server is not known, so no
                // revoke command can name it (never a guess or an old name).
                "key_name": .optional(record.keyName),
                "key_deleted": .bool(record.keyDeleted),
            ]
        }
    }

    /// `servers.remove_key` (Edit → Remove key): the server stays listed.
    /// The reply is made only from what the deletion did, as for `remove`.
    func removeKey(_ reference: String) throws -> JSONValue {
        let entry = try resolve(reference, in: try readable())
        let edits = edits
        switch write({ edits.forgetKey(entry.id, in: $0) }) {
        case .removed(let record):
            return [
                "server": serverJSON(record.entry, position: record.position, hasKey: false),
                "key_name": .optional(record.keyName),
                // false: an earlier item of this server that the Keychain
                // kept may still hold the key (deleted at the next change).
                "key_deleted": .bool(record.keyDeleted),
            ]
        case .gone:
            throw ControlError(.notFound, "\(entry.displayName) is no longer in the list. Nothing was changed.", hint: "voice-hub servers list")
        case .keychainFailed:
            throw ControlError(.failed, "Couldn't delete the key from this Mac's Keychain. Nothing was changed.")
        }
    }

    /// `servers.reset` (Reset list): replaces a saved list this build can't
    /// read with an empty one; speech runs on this Mac.
    func reset() throws -> JSONValue {
        guard store.savedListUnreadable else {
            throw ControlError(.failed, "The saved server list can be read, so there is nothing to reset. Nothing was changed.",
                               hint: "Remove servers one by one: voice-hub --yes servers remove <server>")
        }
        guard write({ $0.resetUnreadableList() }) else {
            throw ControlError(.failed, "Couldn't reset the saved server list. It was kept as it is.")
        }
        return list()
    }

    // MARK: check

    /// `servers.check` (Check): asks the server, as the pane's light does.
    func check(_ reference: String) throws -> JSONValue {
        let entry = try resolve(reference, in: try readable())
        return try checked(entry.id, outcome: nil)
    }

    // MARK: JSON

    func serverJSON(_ server: SpeechServer, position: Int, hasKey: Bool? = nil) -> JSONValue {
        let hasKey = hasKey ?? keyStore.hasKey(server: server.keyAccount)
        return [
            "position": .int(position),
            "id": .string(server.id),
            "name": .string(server.name),
            "display_name": .string(server.displayName),
            "reported_name": .optional(server.reportedName),
            "port": .int(server.port),
            "addresses": .array(server.addresses.map { record in
                [
                    "host": .string(record.host),
                    "network": .string(record.network.rawValue),
                    "source": .string(record.source.rawValue),
                    "dns_name": .optional(record.dnsName),
                    // As the detail's [Remove] (`ServerAddressRow`): typed, and never the last one.
                    "removable": .bool(record.source == .typed && server.addresses.count > 1),
                ]
            }),
            "bound": .bool(server.serverID != nil),
            "server_id": .optional(server.serverID),
            "key_name": .optional(server.keyName),
            "has_key": .bool(hasKey),
            "damaged": .bool(server.isDamaged),
            "light": Self.lightJSON(server.endpoint == nil || !hasKey ? .notSetUp : .notChecked),
        ]
    }

    /// One light as the pane shows it, with its words (EN).
    static func lightJSON(_ light: ServerLight) -> JSONValue {
        var object: [String: JSONValue] = ["title": .string(light.titleKey), "detail": .string(light.detailKey)]
        switch light {
        case .notSetUp: object["state"] = "not_set_up"
        case .notChecked: object["state"] = "not_checked"
        case .checking: object["state"] = "checking"
        case .ready(let engines):
            object["state"] = "ready"
            object["engines"] = ["whisper": .bool(engines.whisper), "kokoro": .bool(engines.kokoro), "piper": .bool(engines.piper)]
        case .offline(let cause):
            object["state"] = "offline"
            switch cause {
            case .unreachable: object["cause"] = "unreachable"
            case .timeout: object["cause"] = "timeout"
            case .refused: object["cause"] = "refused"
            case .error: object["cause"] = "error"
            case .blockedOnThisMac: object["cause"] = "blocked_on_this_mac"
            case .networkClosed(let network):
                object["cause"] = "network_closed"
                object["network"] = .string(network)
            }
        case .badKey(let problem):
            object["state"] = "bad_key"
            switch problem {
            case .missing: object["problem"] = "missing"
            case .invalid: object["problem"] = "invalid"
            case .revoked: object["problem"] = "revoked"
            case .expired: object["problem"] = "expired"
            case .missingScope: object["problem"] = "missing_scope"
            }
        }
        return .object(object)
    }

    // MARK: Private

    private static let unreadable = ControlError(
        .failed, "The saved server list can't be read by this version of Voice Hub. It was kept as it is, speech runs on this Mac, and nothing was changed.",
        hint: "To start a new list, reset it (the unreadable one is replaced by an empty one): voice-hub --yes servers reset",
        details: ["list_unreadable": true])

    private func readable() throws -> SpeechServerSettings {
        guard !store.savedListUnreadable else { throw Self.unreadable }
        return store.load()
    }

    /// `<server>`: its id, its name as listed (any case; it must name one
    /// server), or its number in the list (1 is asked first).
    func resolve(_ reference: String, in settings: SpeechServerSettings) throws -> SpeechServer {
        let text = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let server = settings.server(id: text.lowercased()) { return server }
        let named = settings.servers.filter { $0.displayName.caseInsensitiveCompare(text) == .orderedSame }
        if named.count == 1 { return named[0] }
        if named.count > 1 {
            throw ControlError(.invalidArgument, "\(named.count) servers are called \(text). Name one by its id or number.",
                               hint: "voice-hub servers list", details: ["ids": .array(named.map { .string($0.id) })])
        }
        if text.allSatisfy(\.isASCII), let number = Int(text), number >= 1, number <= settings.servers.count {
            return settings.servers[number - 1]
        }
        throw ControlError(.notFound, "No speech server \(text) in the list.", hint: "voice-hub servers list")
    }

    /// A damaged entry is kept as saved and never used.
    private func usable(_ entry: SpeechServer) throws -> SpeechServer {
        guard !entry.isDamaged else {
            throw ControlError(.failed, "\(entry.displayName) is damaged: it is kept as it was saved and never used. Nothing was changed.",
                               hint: "Remove it and add the server again: voice-hub --yes servers remove \(entry.id)")
        }
        return entry
    }

    private func roomForOneMore(_ settings: SpeechServerSettings) throws {
        guard settings.servers.count < SpeechServerSettings.maximumServers else {
            throw ControlError(.invalidArgument, ServerFormError.tooManyServers.messageKey, hint: "voice-hub --yes servers remove <server>")
        }
    }

    private func checkedName(_ raw: String) throws -> String {
        guard raw.trimmingCharacters(in: .whitespacesAndNewlines).count <= SpeechServer.maximumNameLength else {
            throw ControlError(.invalidArgument, "The name is too long: at most \(SpeechServer.maximumNameLength) characters.")
        }
        return SpeechServer.cleanName(raw) ?? ""
    }

    /// Never repeats what was given: it may be most of a code.
    private func checkCode(_ code: String) throws {
        guard PairingWindow.normalized(code) != nil else {
            throw ControlError(.invalidArgument, "That isn't a pairing code: it has the 8 letters and digits that voice-hub pair shows on the server. Nothing was sent.")
        }
    }

    private func numericHost(_ raw: String) throws -> String {
        guard let host = ServerAddress.normalizedHost(raw) else {
            throw ControlError(.invalidArgument, ServerFormError.invalidHost.messageKey)
        }
        return host
    }

    /// The name to pair under on that server: its key's own name when the
    /// server said it (the server replaces a key by name), else this Mac's.
    private func keyName(_ entry: SpeechServer) -> String {
        knownKeyName(entry) ?? thisMacName
    }

    /// The name of this Mac's key on that server, only as the server said it
    /// for the key the entry uses now (`SpeechServer.keyName`); nil when
    /// that is not known (never this Mac's name as a guess).
    private func knownKeyName(_ entry: SpeechServer) -> String? {
        guard let saved = entry.keyName, !saved.isEmpty else { return nil }
        return saved
    }

    private func serverResult(_ id: String) throws -> [String: JSONValue] {
        let settings = store.load()
        guard let index = settings.servers.firstIndex(where: { $0.id == id }) else {
            throw ControlError(.failed, "The server is no longer in the list.", hint: "voice-hub servers list")
        }
        return ["server": serverJSON(settings.servers[index], position: index + 1)]
    }

    /// The Keychain must be able to read `entry`'s saved key before anything
    /// replaces it (or a code is used up for it): an unreadable key aborts
    /// with an error, before any write.
    private func keyReadable(_ entry: SpeechServer) throws {
        do { _ = try keyStore.loadKey(server: entry.keyAccount) } catch {
            throw Self.keyUnreadable(entry.displayName)
        }
    }

    private static func keyUnreadable(_ name: String) -> ControlError {
        ControlError(.failed, "This Mac's Keychain couldn't read the saved key of \(name), so it was not replaced. Nothing was sent or written.",
                     hint: "Unlock the login keychain, then run the command again.", details: ["outcome": "key_unreadable"])
    }

    /// What saving a key came to, in words for a command. Whatever is not a
    /// success changed nothing: the list is as it was and the saved key is
    /// the one it was (the new key's item never became the entry's).
    private func keyResult(_ result: SpeechServerEdits.KeySave, server: SpeechServer?) throws -> SpeechServer {
        switch result {
        case .saved(let server, _): return server
        case .invalid(let error): throw Self.formError(error)
        case .keychainFailed: throw ControlError(.failed, ServerFormError.keychainFailed.messageKey + " Nothing was saved.")
        case .keyUnreadable: throw Self.keyUnreadable(server?.displayName ?? "the server")
        case .listNotSaved:
            throw ControlError(.failed, "The list couldn't be saved. Nothing was changed: no key was added or replaced.",
                               details: ["outcome": "not_saved"])
        case .gone:
            throw ControlError(.failed, "The server is no longer in the list. Nothing was saved.", hint: "voice-hub servers list",
                               details: ["outcome": "gone"])
        case .cancelled:
            throw ControlError(.failed, "Cancelled. Nothing was saved.", details: ["outcome": "cancelled"])
        }
    }

    /// Checks the server as the pane does right after Connect, and saves the
    /// name it reports and the name it gives the key the check used, only
    /// while the entry still names that key (`deliver`, `saveChecked`).
    private func checked(_ id: String, outcome: String?) throws -> JSONValue {
        guard let entry = store.load().server(id: id) else {
            throw ControlError(.failed, "The server is no longer in the list.", hint: "voice-hub servers list")
        }
        let paths = paths ?? SpeechServersModel.checkPaths(store: store, keyStore: keyStore, dial: dial, environment: environment)
        let probe = SpeechServersModel.probe(entry, keyStore: keyStore, paths: paths, makeService: makeService)
        // As saved now (the check may have bound it, #116), as the pane's `deliver` compares.
        let current = store.load().server(id: id) ?? entry
        let reported = probe.reportedName.flatMap { current.reportedName == $0 ? nil : $0 }
        let keyName = probe.keyName.flatMap { current.keyName == $0 ? nil : $0 }
        if reported != nil || keyName != nil {
            let edits = edits
            _ = write { edits.saveChecked(reportedName: reported, keyName: keyName, of: entry, in: $0) }
        }
        var result = try serverResult(id)
        result["light"] = Self.lightJSON(probe.light)
        if let outcome {
            result["outcome"] = .string(outcome)
            result["speech_engine"] = .string(store.load().location.rawValue)
        }
        return .object(result)
    }

    /// What pairing came to, as the pane says it (B5–B7), in words for a
    /// command: each refusal names what to run next. Never the code or a key.
    private func finish(_ outcome: ServerPairOutcome, server: String, address: String, keyName: String) throws -> JSONValue {
        let pairCommand = "voice-hub --yes pair \(keyName)"
        func failure(_ code: ControlErrorCode, _ message: String, hint: String? = nil, _ name: String,
                     _ extra: [String: JSONValue] = [:]) -> ControlError {
            var details: [String: JSONValue] = ["outcome": .string(name)]
            details.merge(extra) { _, new in new }
            return ControlError(code, message, hint: hint, details: .object(details))
        }
        switch outcome {
        // The speech servers were selected in the same write.
        case .added(let id):
            return try checked(id, outcome: "added")
        case .pairedAgain(let id):
            return try checked(id, outcome: "paired_again")
        case .keyUnreadable:
            throw Self.keyUnreadable(server)
        case .alreadyAdded(let entryID):
            let name = store.load().server(id: entryID)?.displayName ?? server
            throw failure(.failed, "\(name) is already in the list. Nothing was sent, so the code still works.",
                          hint: "Pair it again (its key on this Mac is replaced): voice-hub --yes servers pair-again \(entryID) --code -",
                          "already_added", ["server": .string(entryID)])
        case .wrongCode(let left):
            if let left, left > 0 {
                throw failure(.unauthorized, "Wrong code. \(left) tries left.", "wrong_code", ["tries_left": .int(left)])
            }
            throw failure(.unauthorized, "Wrong code. That code is closed now.", hint: "On \(server) run \(pairCommand) again.",
                          "wrong_code", ["tries_left": .int(0)])
        case .codeClosed:
            throw failure(.unauthorized, "That code was used or has expired.", hint: "On \(server) run \(pairCommand) again.", "code_closed")
        case .notWaiting:
            throw failure(.failed, "\(server) isn't waiting for a device.", hint: "On \(server) run: \(pairCommand)", "not_waiting")
        case .olderServer:
            throw failure(.unavailable, "\(server) runs an older Voice Hub without pairing codes. Nothing was sent.",
                          hint: "Update it, or use a key: on the server run voice-hub --yes keys create \(keyName) --to-file \(keyName).key, then here voice-hub --yes servers add <ip> --key-file <file>",
                          "older_server")
        case .unfinished:
            throw failure(.failed, "Pairing didn't finish: \(server) may have made the key, but this Mac didn't get it. Nothing was added.",
                          hint: "On \(server) run: \(pairCommand)", "unfinished")
        case .refused(let reason):
            throw failure(.failed, SpeechServersModel.refusalWords(reason, server: server, address: address), "refused",
                          ["reason": .string(reason.code)])
        case .notSaved(let pending):
            let name = pending.keyName ?? keyName
            throw failure(.failed, "Couldn't save the key in this Mac's Keychain. Nothing was added. \(server) made a key for \(name) that this Mac didn't keep.",
                          hint: "Remove it there: voice-hub --yes keys revoke \(name)", "not_saved", ["key_name": .string(name)])
        case .sameServer(let other):
            let name = store.load().server(id: other)?.displayName ?? server
            throw failure(.failed, "This server is already in the list as \(name). Nothing was added.", "same_server",
                          ["server": .string(other)])
        case .invalid:
            throw failure(.invalidArgument, "Check the address and port. Nothing was sent.", "invalid")
        case .cancelled:
            throw failure(.failed, "Cancelled before the code was sent. Nothing was sent or saved.", "cancelled")
        case .abandoned(let made):
            let name = made ?? keyName
            throw failure(.failed, "Cancelled after the code was used: \(server) made a key for \(name) that this Mac didn't keep. Nothing was added.",
                          hint: "Remove it there: voice-hub --yes keys revoke \(name)", "abandoned", ["key_name": .string(name)])
        }
    }

    private static func formError(_ error: ServerFormError) -> ControlError {
        switch error {
        case .keychainFailed: return ControlError(.failed, error.messageKey)
        case .missingKey: return ControlError(.invalidArgument, "No key was given.")
        default: return ControlError(.invalidArgument, error.messageKey)
        }
    }
}

#if canImport(Security) && canImport(SystemConfiguration)
extension SpeechServerCommands {
    /// The app's own list, login Keychain, network and counters: what the
    /// pane's model uses (`SpeechServersModel.init()`).
    static func live() -> SpeechServerCommands {
        SpeechServerCommands(store: SpeechServerSettingsStore(), keyStore: KeychainServerKeyStore.shared,
                             environment: { ServerNetworkWatcher.currentEnvironment() },
                             paths: SpeechServerRouter.shared.paths,
                             makeBrowser: { ServerBrowser() },
                             forgetCounts: { ServerFallbackLog.shared.forget(server: $0) },
                             thisMacName: ThisMacPairingName.from(SCDynamicStoreCopyComputerName(nil, nil) as String?))
    }
}
#endif

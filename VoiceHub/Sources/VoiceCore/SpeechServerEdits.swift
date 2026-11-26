import Foundation

// Speech servers (#80 PR 4, #96, #103): the edits Settings → Models makes to
// the server list, in one place, so `voice-hub servers …` makes them the same
// way. Each one is an operation of the list's one owner
// (`SpeechServerWriter`): it is given the owner's `Transaction`, so it runs
// alone, on the list as it is saved at that moment, and keeps no copy.
// `SpeechServersModel` enqueues them; the control commands
// (`SpeechServerCommands`) wait for them on their background queue.
// Foundation only: tested against a scratch settings store and an in-memory
// key store.

struct SpeechServerEdits {
    typealias Transaction = SpeechServerWriter.Transaction

    /// Forgets a removed server's counters (`ServerFallbackLog`).
    var forgetCounts: (String) -> Void = { _ in }

    // MARK: Rename (D)

    enum Rename: Equatable {
        /// Saved. `duplicate`: another server already shows this name (D3, allowed).
        case renamed(SpeechServer, duplicate: String?)
        /// D2: more than `SpeechServer.maximumNameLength` characters.
        case tooLong
        /// The entry is gone or damaged: nothing changed.
        case gone
        /// D4: the list did not take the new name; the server keeps `oldName`.
        case notSaved(oldName: String)
    }

    /// The name on this Mac (empty = the server's own). Only `name` changes.
    func rename(_ id: String, to raw: String, in tx: Transaction) -> Rename {
        guard let entry = tx.load().server(id: id), !entry.isDamaged else { return .gone }
        if ServerRename.check(raw, id: id, in: tx.load()) == .tooLong { return .tooLong }
        var check = ServerRename.Check.ok
        var renamed: SpeechServer?
        let result = tx.update { settings in
            guard var server = settings.server(id: id), !server.isDamaged else { return false }
            check = ServerRename.check(raw, id: id, in: settings)
            server.name = SpeechServer.cleanName(raw) ?? ""
            settings.upsert(server)
            renamed = server
            return true
        }
        switch result {
        case .saved:
            guard let renamed else { return .gone }
            if case .duplicate(let other) = check { return .renamed(renamed, duplicate: other) }
            return .renamed(renamed, duplicate: nil)
        case .declined:
            return .gone
        case .notSaved, .cancelled:
            return .notSaved(oldName: entry.displayName)
        }
    }

    // MARK: Addresses (C1)

    enum AddressRemoval: Equatable {
        case removed
        /// The entry is gone.
        case gone
        /// The last address stays: without it the server can't be reached.
        case lastAddress
        /// No typed address `host` (learned addresses are only replaced by learning).
        case notTyped
        /// The list did not take the change: nothing changed.
        case notSaved
    }

    /// C1 [Remove] on a typed address.
    func removeTypedAddress(_ host: String, from id: String, in tx: Transaction) -> AddressRemoval {
        var refusal: AddressRemoval = .gone
        let result = tx.update { settings in
            guard let server = settings.server(id: id) else { refusal = .gone; return false }
            guard server.addresses.count > 1 else { refusal = .lastAddress; return false }
            do {
                guard try settings.removeAddress(host, source: .typed, from: id) else { refusal = .notTyped; return false }
            } catch {
                refusal = .notSaved
                return false
            }
            return true
        }
        switch result {
        case .saved: return .removed
        case .declined: return refusal
        case .notSaved, .cancelled: return .notSaved
        }
    }

    // MARK: Order, engine choice

    /// Moves a server one place up (`-1`) or down (`1`); past either end it
    /// stays. Returns the list as saved, and whether the change was saved
    /// (verified): when it was not, the list is what it was.
    func move(_ id: String, by offset: Int, in tx: Transaction) -> (settings: SpeechServerSettings, saved: Bool) {
        switch tx.update({ $0.move(id: id, by: offset); return true }) {
        case .saved(let settings): return (settings, true)
        case .declined, .notSaved, .cancelled: return (tx.load(), false)
        }
    }

    /// The engine choice (This Mac or the speech servers). Returns the list
    /// as saved, and whether the choice was saved.
    func setLocation(_ location: SpeechEngineLocation, in tx: Transaction) -> (settings: SpeechServerSettings, saved: Bool) {
        switch tx.update({ $0.location = location; return true }) {
        case .saved(let settings): return (settings, true)
        case .declined, .notSaved, .cancelled: return (tx.load(), false)
        }
    }

    // MARK: Removal, keys

    /// What Remove or Remove key did, put together by the list's owner inside
    /// the operation, at the moment of it (PR #105 round 7). A reply is made
    /// from this alone: never from a copy of the entry read before the
    /// operation's turn came, which an edit queued before it may have changed.
    struct KeyRemovalRecord: Equatable {
        /// The entry exactly as it was when it was removed (Remove), or when
        /// its key was deleted (Remove key).
        let entry: SpeechServer
        /// Its place in the list at that moment (1 is asked first).
        let position: Int
        /// Every Keychain item recorded for the server (its own item, the
        /// old single item it read, an earlier item not yet deleted), and
        /// what came of each.
        let items: [SpeechServerWriter.RecordedItem: SpeechServerWriter.ItemOutcome]
        /// No item recorded for the server can still hold its key (false:
        /// one may; it is deleted at the next change, and nothing uses it).
        let keyDeleted: Bool

        /// The key's name on the server at that moment, as the entry held it:
        /// only ever written with the item it names (`SpeechServer.keyName`).
        /// nil when unknown: no revoke command can name it.
        var keyName: String? {
            guard let name = entry.keyName, !name.isEmpty else { return nil }
            return name
        }

        init(entry: SpeechServer, position: Int, _ retirement: SpeechServerWriter.Retirement) {
            self.entry = entry
            self.position = position
            items = retirement.items
            keyDeleted = retirement.keyGone
        }
    }

    enum Removal: Equatable {
        /// The server is no longer listed; `record` says what the removal
        /// did: the entry as removed, its key's name then, and every item
        /// recorded for it (its own item and earlier items the Keychain kept).
        case removed(SpeechServerSettings, record: KeyRemovalRecord)
        /// The entry is gone already.
        case gone
        /// The list did not take the change: the server and its key are as
        /// they were.
        case notSaved
    }

    /// Removes the server, then its key, and forgets its counters. The list
    /// stops naming the key's item first (switch), so a refused delete
    /// leaves only an item nothing uses (delete-old).
    ///
    /// Record the current account before switching the list so the next
    /// operation can finish an interrupted delete.
    func remove(_ id: String, in tx: Transaction) -> Removal {
        guard !tx.listUnreadable else { return .notSaved }
        guard let entry = tx.load().server(id: id) else { return .gone }
        var items: [SpeechServerWriter.RecordedItem] = [.item(entry.keyAccount)]
        // Recorded before the switch: whatever stops the delete, the next
        // change finds every item.
        guard tx.record(items) else { return .notSaved }
        // The entry as the write that removes it finds it, and its place.
        var removed: (entry: SpeechServer, position: Int)?
        let result = tx.update { settings in
            removed = settings.servers.firstIndex { $0.id == id }.map { (settings.servers[$0], $0 + 1) }
            guard removed != nil else { return false }
            settings.remove(id: id)
            return true
        }
        switch result {
        case .saved(let settings):
            guard let removed else { return .gone }
            if !items.contains(.item(removed.entry.keyAccount)) { items.append(.item(removed.entry.keyAccount)) }
            // Each item is addressed, earlier ones of this server still
            // recorded too: deleted only when no item of it is left.
            let retirement = tx.retireItems(of: id, items)
            forgetCounts(id)
            return .removed(settings, record: KeyRemovalRecord(entry: removed.entry, position: removed.position, retirement))
        case .declined:
            return .gone
        case .notSaved, .cancelled:
            return .notSaved
        }
    }

    enum KeyRemoval: Equatable {
        /// The entry's item is deleted; `record` says what else came of the
        /// items recorded for the server (an earlier item the Keychain kept).
        case removed(record: KeyRemovalRecord)
        /// The entry is gone.
        case gone
        /// The Keychain refused: the key is as it was.
        case keychainFailed
    }

    /// Removes the server's key from the Keychain; the server stays listed.
    /// Earlier items of it still recorded (none of them in use) are
    /// deleted too, and said when one is kept. The record names every item
    /// the deletion addressed, the way Remove's does (#107): the entry's own
    /// item and earlier ones, as each retry came out (`Transaction.deleteKey(of:)`).
    func forgetKey(_ id: String, in tx: Transaction) -> KeyRemoval {
        let settings = tx.load()
        guard let index = settings.servers.firstIndex(where: { $0.id == id }) else { return .gone }
        let entry = settings.servers[index]
        let retirement: SpeechServerWriter.Retirement
        do { retirement = try tx.deleteKey(of: entry) } catch { return .keychainFailed }
        return .removed(record: KeyRemovalRecord(entry: entry, position: index + 1, retirement))
    }

    // MARK: After a check

    /// After a check of `checked` (the entry as it was when its key was read
    /// for the check): the server's own name (it names the server until the
    /// user picks one), and the name the server's
    /// `/server/info` gave for the key the check used (`keyName`). The key
    /// name is saved only while the entry still names that same item and is
    /// bound to the same server (compare-and-set): a key replaced, or a
    /// binding changed, since the check started keeps what that newer write
    /// set. Anything else on the list is as saved now. Returns the list, or
    /// nil when there was nothing to save, the entry is gone, or the list
    /// did not take it.
    func saveChecked(reportedName: String?, keyName: String?, of checked: SpeechServer,
                     in tx: Transaction) -> SpeechServerSettings? {
        guard reportedName != nil || keyName != nil else { return nil }
        let result = tx.update { settings in
            guard var server = settings.server(id: checked.id), !server.isDamaged else { return false }
            if let reportedName { server.reportedName = reportedName }
            if let keyName, let bound = server.serverID, bound == checked.serverID, server.keyItem == checked.keyItem {
                server.keyName = keyName
            }
            settings.upsert(server)
            return true
        }
        if case .saved(let settings) = result { return settings }
        return nil
    }

    // MARK: Keys from the form or a file

    enum KeySave: Equatable {
        /// Saved, and the speech servers are selected.
        case saved(SpeechServer, SpeechServerSettings)
        /// A value of the form is wrong: nothing was saved.
        case invalid(ServerFormError)
        /// The Keychain refused to write the new key: nothing was saved.
        case keychainFailed
        /// The Keychain refused to read the server's current key: nothing
        /// was written.
        case keyUnreadable
        /// The list can't be read or did not take the write: nothing was
        /// saved (the new key's item is gone again).
        case listNotSaved
        /// The server being edited was removed meanwhile: it is not brought
        /// back, and no key is left for it.
        case gone
        /// The command that asked is gone, or the form was cancelled, before
        /// the switch: nothing was saved.
        case cancelled
    }

    /// Connect with a key (Use a key instead…, Edit): the whole form is
    /// checked; then the entry (`editing`, or a new one) is saved on the
    /// list as it is saved now and the speech servers are selected. A new
    /// key goes to a new item and the entry is switched to it in the same
    /// write (`Transaction.writeKey`). An entry being edited that was
    /// removed is not brought back (`gone`). `isCancelled` is asked before
    /// anything is written and right before the switch.
    func save(_ form: ServerForm, editing: SpeechServer?, hasSavedKey: Bool,
              isCancelled: () -> Bool = { false }, in tx: Transaction) -> KeySave {
        let checked: ServerForm.Checked
        switch form.check(hasSavedKey: hasSavedKey) {
        case .failure(let error): return .invalid(error)
        case .success(let value): checked = value
        }
        if tx.listUnreadable { return .listNotSaved }
        if isCancelled() { return .cancelled }
        let template = editing ?? SpeechServer()
        let id = template.id
        var saved: SpeechServer?
        /// The form's change on `settings`; nil when made, else why not.
        /// `keyWritten`: the switch to a new key (in `keyItem`, or the item
        /// named after a new entry's id).
        func change(_ settings: inout SpeechServerSettings, keyWritten: Bool, keyItem: String?) -> KeySave? {
            var server: SpeechServer
            if editing != nil {
                guard let current = settings.server(id: id), !current.isDamaged else { return .gone }
                server = current
            } else {
                guard settings.server(id: id) == nil else { return .invalid(.tooManyServers) }
                guard settings.servers.count < SpeechServerSettings.maximumServers else { return .invalid(.tooManyServers) }
                server = template
            }
            let addressChanged = server.host != checked.endpoint.host || server.port != checked.endpoint.port
            server.name = checked.name
            server.host = checked.endpoint.host
            server.port = checked.endpoint.port
            if keyWritten {
                server.keyItem = keyItem
                // The key's name on the server travels with its item, in this
                // same write: unknown until a check of the new key says it
                // (`saveChecked`), never the name of the key it replaces.
                server.keyName = nil
            }
            // Another address may be another machine: its own name comes with the next check.
            if addressChanged { server.reportedName = nil }
            settings.location = .servers
            settings.upsert(server)
            saved = server
            return nil
        }
        guard let newKey = checked.newKey else {
            // No new key: only the list is written.
            var refusal: KeySave?
            let result = tx.update(isCancelled: isCancelled) { settings in
                refusal = change(&settings, keyWritten: false, keyItem: nil)
                return refusal == nil
            }
            switch result {
            case .saved(let settings):
                guard let saved else { return .listNotSaved }
                return .saved(saved, settings)
            case .declined: return refusal ?? .listNotSaved
            case .notSaved: return .listNotSaved
            case .cancelled: return .cancelled
            }
        }
        switch tx.writeKey(newKey, for: id, isCancelled: isCancelled, { settings, item in change(&settings, keyWritten: true, keyItem: item) }) {
        case .switched(let settings):
            guard let saved else { return .listNotSaved }
            return .saved(saved, settings)
        case .refused(let refusal): return refusal
        case .listNotSaved: return .listNotSaved
        case .cancelled: return .cancelled
        case .keychainFailed: return .keychainFailed
        case .keyUnreadable: return .keyUnreadable
        }
    }

    /// Pair again with a key (`voice-hub servers pair-again --key-file`): the
    /// key goes to a new item, and the entry, as it is saved now, is switched
    /// to it; the speech servers are selected. In the same write the key's
    /// name becomes unknown: it was the replaced key's, and only a check of
    /// the new key says the new one's (`saveChecked`). Nothing else of the
    /// entry is written. A server removed meanwhile stays removed (`gone`).
    func replaceKey(_ id: String, with rawKey: String, isCancelled: () -> Bool = { false }, in tx: Transaction) -> KeySave {
        guard let newKey = ServerKeyFormat.normalized(rawKey.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .invalid(.invalidKey)
        }
        if tx.listUnreadable { return .listNotSaved }
        guard let entry = tx.load().server(id: id), !entry.isDamaged else { return .gone }
        if case .unreadable = tx.readKey(entry) { return .keyUnreadable }
        var saved: SpeechServer?
        let result = tx.writeKey(newKey, for: id, isCancelled: isCancelled) { settings, item -> KeySave? in
            guard var current = settings.server(id: id), !current.isDamaged else { return .gone }
            current.keyItem = item
            current.keyName = nil
            settings.upsert(current)
            settings.location = .servers
            saved = current
            return nil
        }
        switch result {
        case .switched(let settings):
            guard let saved else { return .listNotSaved }
            return .saved(saved, settings)
        case .refused(let refusal): return refusal
        case .listNotSaved: return .listNotSaved
        case .cancelled: return .cancelled
        case .keychainFailed: return .keychainFailed
        case .keyUnreadable: return .keyUnreadable
        }
    }
}

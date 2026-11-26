import Foundation

// Speech servers (#103): the one owner of every write to the saved server
// list and to the servers' Keychain items. Settings → Models
// (`SpeechServersModel`), `voice-hub servers …` (`SpeechServerCommands`),
// pairing (`SpeechServerConnect`), the router's binding and learning
// (`SpeechServerPaths`) all hand their writes to it; nothing else writes
// the list or a key.
//
// - One serial queue per saved list: operations run one at a time, in the
//   order they arrive. An operation runs to its end before the next starts,
//   so no undo is ever needed and none exists.
// - A key is never replaced in place: write-new, switch, delete-old. The
//   new key goes to a new Keychain item (`SpeechServer.keyItem`), the list
//   is then switched to it in one checked write, and only after that is
//   the old item deleted. A failure before the switch leaves the old key and
//   the list as they were (the new item is deleted again). A failure after
//   it leaves only an item nothing uses, which the next operation deletes
//   (one diagnostics line). Cancelling means the operation never reaches the
//   switch.
// - No lock is held and no observer of ours runs inside an operation:
//   `.speechServersChanged` is posted after it, asynchronously on the main
//   queue.
// - The main thread never waits for an operation. An operation writes
//   preferences, and each write posts `UserDefaults.didChangeNotification`
//   on the owner's queue; an observer registered with `queue: .main` (the
//   popover's `ServerSpeechStatusModel`) makes that post wait until the main
//   queue has run it. A main thread waiting for the owner would wait for
//   itself. So the pane and every other main-thread caller hand operations
//   over with `enqueue` and get the answer asynchronously on the main queue;
//   only background threads wait (`perform`, which traps on the main queue).
// Foundation only: tested with scratch preferences and in-memory keys.

final class SpeechServerWriter: @unchecked Sendable {
    /// The owner of the list saved in `store.defaults` (one per preferences
    /// object, for the life of the process).
    static func owner(of store: SpeechServerSettingsStore) -> SpeechServerWriter {
        registryLock.lock(); defer { registryLock.unlock() }
        let id = ObjectIdentifier(store.defaults)
        if let owner = registry[id] { return owner }
        let owner = SpeechServerWriter(store: store)
        registry[id] = owner
        return owner
    }

    private static let registryLock = NSLock()
    /// Holds each owner, and so its preferences object: an identifier is
    /// never reused for another one.
    private static var registry: [ObjectIdentifier: SpeechServerWriter] = [:]
    private static let current = DispatchSpecificKey<ObjectIdentifier>()

    /// The list's store, with its own `.speechServersChanged` posts off:
    /// this owner posts once, after each operation.
    fileprivate let store: SpeechServerSettingsStore
    /// Where `.speechServersChanged` goes (the store's center).
    let notifications: NotificationCenter
    private let queue: DispatchQueue
    /// One line per item deleted because nothing used it any more. Never a key.
    var log: (String) -> Void = { Diagnostics.log($0, to: Paths.diagnosticLog) }
    /// A new key's `keyItem` (tests pin it).
    var makeKeyItem: () -> String = SpeechServer.newKeyItem

    private init(store: SpeechServerSettingsStore) {
        var silent = store
        silent.announcesSaves = false
        self.store = silent
        notifications = store.notifications
        queue = DispatchQueue(label: "voicehub.speech-servers.writes", qos: .userInitiated)
        queue.setSpecific(key: Self.current, value: ObjectIdentifier(self))
    }

    /// True while this owner's operation runs on the calling thread.
    var isCurrent: Bool { DispatchQueue.getSpecific(key: Self.current) == ObjectIdentifier(self) }

    // MARK: Running operations

    /// Runs `operation` after every operation handed over before it, and
    /// hands its result to `done` asynchronously on the main queue. Returns
    /// at once: the way for the main thread, which never waits for this
    /// queue. `keys`: the Keychain the operation writes, nil for a list-only
    /// one.
    func enqueue<T>(keys: ServerKeyStore?, _ operation: @escaping (Transaction) -> T,
                    then done: @escaping (T) -> Void = { _ in }) {
        queue.async {
            let result = self.run(keys, operation)
            DispatchQueue.main.async { done(result) }
        }
    }

    /// Runs `operation` after every operation handed over before it, and
    /// waits for it. Background threads only (control commands, the router,
    /// pairing): on the main queue it traps, because
    /// the operation may post a notification that waits for the main queue
    /// (see the top of this file). Called from inside an operation (on this
    /// queue), it runs in place: waiting would never end.
    func perform<T>(keys: ServerKeyStore?, _ operation: (Transaction) -> T) -> T {
        dispatchPrecondition(condition: .notOnQueue(.main))
        if isCurrent { return run(keys, operation) }
        return queue.sync { run(keys, operation) }
    }

    private func run<T>(_ keys: ServerKeyStore?, _ operation: (Transaction) -> T) -> T {
        let swept = keys.map(sweep) ?? [:]
        let transaction = Transaction(owner: self, keys: keys, swept: swept)
        let result = operation(transaction)
        transaction.isOpen = false
        if transaction.changed {
            let center = notifications
            DispatchQueue.main.async { center.post(name: .speechServersChanged, object: nil) }
        }
        return result
    }

    // MARK: Items to check

    /// The Keychain items an operation wrote or is retiring, saved before
    /// the Keychain is touched: a JSON array of `RecordedItem`s. Whatever a
    /// crash, a refused delete or a refused list write leaves behind is in
    /// it, and the next operation deletes every one the saved list does not
    /// use.
    static let itemsToCheckKey = "speech.keyItemsToCheck"

    /// One item the record names, with what addresses it, so its identity
    /// travels with the record and never depends on another record that may
    /// be gone by the time it is deleted.
    enum RecordedItem: Hashable, Comparable, Codable {
        /// An entry's own item: `<id>` or `<id>.<keyItem>` (the account
        /// `ServerKeyStore` takes). Saved as that string.
        case item(String)
        /// Decode old cleanup records without trying to address their old
        /// Keychain item. A mixed record must still sweep current accounts.
        /// Kept as `{"legacy_item_of": "<id>"}`, never a current account.
        case legacyItem(of: String)

        private enum Keys: String, CodingKey { case legacyItemOf = "legacy_item_of" }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), let account = try? single.decode(String.self) {
                guard SpeechServerWriter.isAccount(account) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an item"))
                }
                self = .item(account)
                return
            }
            let object = try decoder.container(keyedBy: Keys.self)
            guard object.allKeys == [.legacyItemOf] else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an item"))
            }
            let id = try object.decode(String.self, forKey: .legacyItemOf)
            guard SpeechServerWriter.isID(id) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an id"))
            }
            self = .legacyItem(of: id)
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .item(let account):
                var single = encoder.singleValueContainer()
                try single.encode(account)
            case .legacyItem(let id):
                var object = encoder.container(keyedBy: Keys.self)
                try object.encode(id, forKey: .legacyItemOf)
            }
        }

        private var sortKey: String {
            switch self {
            case .item(let account): return "0 " + account
            case .legacyItem(let id): return "1 " + id
            }
        }

        static func < (a: RecordedItem, b: RecordedItem) -> Bool { a.sortKey < b.sortKey }
    }

    /// The saved items, [] when none, nil when the value is not one this
    /// build writes (nothing is deleted on its say then).
    fileprivate func savedItems() -> [RecordedItem]? {
        guard let value = store.defaults.object(forKey: Self.itemsToCheckKey) else { return [] }
        guard let data = value as? Data, let names = try? JSONDecoder().decode([RecordedItem].self, from: data),
              names.count <= 4 * SpeechServerSettings.maximumServers else { return nil }
        return names
    }

    /// An entry id as the record holds one: not empty, at most 64 characters, no `.`.
    static func isID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && !id.contains(".")
    }

    /// `<id>` or `<id>.<keyItem>`, as this build names items.
    static func isAccount(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard let id = parts.first, !id.isEmpty, id.count <= 64, parts.count <= 2 else { return false }
        return parts.count == 1 || SpeechServer.isKeyItem(String(parts[1]))
    }

    /// Saves `names` (sorted, each once) and reads them back; false when the
    /// preferences did not keep them.
    fileprivate func saveItems(_ names: [RecordedItem]) -> Bool {
        let names = Array(Set(names)).sorted()
        let defaults = store.defaults
        if names.isEmpty {
            defaults.removeObject(forKey: Self.itemsToCheckKey)
        } else {
            guard let data = try? JSONEncoder().encode(names) else { return false }
            defaults.set(data, forKey: Self.itemsToCheckKey)
        }
        guard defaults.synchronize() else { return false }
        return savedItems().map { $0 == names } ?? false
    }

    /// Deletes every recorded item the saved list does not use. An item
    /// the list uses leaves the record (whoever retires it records it again).
    /// Nothing is deleted while the list can't be read, or on a record this
    /// build did not write. Returns each item it tried and whether it is
    /// gone (the operation's `Transaction.swept`).
    private func sweep(_ keys: ServerKeyStore) -> [RecordedItem: Bool] {
        guard let names = savedItems(), !names.isEmpty, !store.savedListUnreadable else { return [:] }
        let settings = store.load()
        var kept: [RecordedItem] = []
        var tried: [RecordedItem: Bool] = [:]
        for name in names where !Self.uses(settings, name) {
            if Self.delete(name, in: keys) {
                log("Speech servers: deleted a Keychain item no server in the list uses any more")
                tried[name] = true
            } else {
                kept.append(name)
                tried[name] = false
            }
        }
        if kept != names { _ = saveItems(kept) }
        return tried
    }

    /// `name` is one of server `id`'s items: its own (`<id>`,
    /// `<id>.<keyItem>`) or the old single item it read.
    static func belongs(_ name: RecordedItem, to id: String) -> Bool {
        switch name {
        case .item(let account): return account == id || account.hasPrefix(id + ".")
        case .legacyItem(let owner): return owner == id
        }
    }

    // MARK: What a key's retirement came to

    /// What came of one Keychain item recorded for a server, as the
    /// operation that retired the server's key saw it (PR #105 round 7).
    enum ItemOutcome: String, Equatable {
        /// This operation deleted it (or the Keychain had nothing there).
        case deleted
        /// Gone before this operation reached it: the run's sweep, right
        /// before the operation, deleted it.
        case absent
        /// The Keychain refused: it stays recorded and is deleted at the
        /// next change. It may still hold the key.
        case refused
        /// The key store can't address it (no old single item there): it
        /// stays recorded. It may still hold the key.
        case notAddressed = "not_addressed"

        /// The item can't hold the key any more.
        var gone: Bool { self == .deleted || self == .absent }
    }

    /// Every Keychain item recorded for one server, with its outcome, put
    /// together inside the operation that retired them.
    struct Retirement: Equatable {
        let items: [RecordedItem: ItemOutcome]
        /// After the operation, no item recorded for the server can still
        /// hold its key: each one is gone, and the record names none of them
        /// any more (an unreadable record says nothing: false).
        let keyGone: Bool
    }

    /// Deletes only current-format items; an old record is not a current
    /// account and is preserved without making any Keychain call for it.
    fileprivate static func delete(_ name: RecordedItem, in keys: ServerKeyStore) -> Bool {
        guard case .item(let account) = name else { return false }
        return (try? keys.deleteKey(server: account)) != nil
    }

    /// The list still names `account`. A damaged entry's items are all its
    /// own: its saved `key_item` is not read, so none of them is ever deleted.
    static func uses(_ settings: SpeechServerSettings, _ account: String) -> Bool {
        settings.servers.contains { server in
            server.isDamaged ? account == server.id || account.hasPrefix(server.id + ".") : server.keyAccount == account
        }
    }

    /// The list still uses `name`. The old single item is used while the
    /// entry that read it is listed at all (damaged or not): it may read it.
    static func uses(_ settings: SpeechServerSettings, _ name: RecordedItem) -> Bool {
        switch name {
        case .item(let account): return uses(settings, account)
        case .legacyItem(let id): return settings.servers.contains { $0.id == id }
        }
    }

    // MARK: Transaction

    /// What an operation can do, while it runs on the owner's queue.
    final class Transaction {
        fileprivate let owner: SpeechServerWriter
        let keys: ServerKeyStore?
        /// The recorded items the sweep right before this operation tried,
        /// and whether each is gone.
        let swept: [RecordedItem: Bool]
        fileprivate var isOpen = true
        /// Something was written: `.speechServersChanged` is posted after.
        fileprivate(set) var changed = false

        fileprivate init(owner: SpeechServerWriter, keys: ServerKeyStore?, swept: [RecordedItem: Bool] = [:]) {
            self.owner = owner
            self.keys = keys
            self.swept = swept
        }

        private var store: SpeechServerSettingsStore {
            precondition(isOpen && owner.isCurrent, "speech-server writes run on their owner's queue")
            return owner.store
        }

        // MARK: The list

        func load() -> SpeechServerSettings { store.load() }
        var listUnreadable: Bool { store.savedListUnreadable }

        /// How often a write that finds the list changed (or being written)
        /// is made again on the newer list.
        static let writeAttempts = 8

        enum Update {
            /// The list now holds the change (verified by the store's commit).
            case saved(SpeechServerSettings)
            /// `change` said no: nothing was written.
            case declined
            /// The store refused the write or could not make it durable (or
            /// the list can't be read): it holds what it held before.
            case notSaved
            /// `isCancelled` was true before the write: nothing was written.
            case cancelled
        }

        /// The one way the list is written: reads it as saved now, lets
        /// `change` edit it, and commits it only while it is still what was
        /// read (`commit(_:ifSavedIs:)`). Success means the store verified
        /// the write. `change` returns false to leave the list as it is.
        func update(isCancelled: () -> Bool = { false }, _ change: (inout SpeechServerSettings) -> Bool) -> Update {
            for attempt in 0..<Self.writeAttempts {
                if attempt > 0 { Thread.sleep(forTimeInterval: 0.02) }
                if isCancelled() { return .cancelled }
                if store.savedListUnreadable { return .notSaved }
                let base = store.load()
                var settings = base
                guard change(&settings) else { return .declined }
                // Asked again right before the write: a cancel never reaches the switch.
                if isCancelled() { return .cancelled }
                if settings == base { return .saved(settings) }
                do {
                    try store.commit(settings, ifSavedIs: base)
                    changed = true
                    return .saved(settings)
                } catch ServerSettingsError.changed {
                    continue
                } catch ServerSettingsError.busy {
                    continue
                } catch {
                    changed = true // the store put the previous list back
                    return .notSaved
                }
            }
            return .notSaved
        }

        /// The user's Reset of a list this build can't read.
        func resetUnreadableList() -> Bool {
            let done = store.resetUnreadableList()
            changed = true
            return done
        }

        // MARK: Keys

        enum KeyRead: Equatable {
            /// The item holds this key, or none (nil).
            case read(String?)
            /// The Keychain refused to read it.
            case unreadable
        }

        /// What `server`'s own item holds.
        func readKey(_ server: SpeechServer) -> KeyRead {
            do { return .read(try keyStore.loadKey(server: server.keyAccount)) } catch { return .unreadable }
        }

        private var keyStore: ServerKeyStore {
            guard let keys else { preconditionFailure("a key operation needs its key store") }
            _ = store
            return keys
        }

        /// What writing a key and switching the list to it came to.
        enum KeySwitch<Refusal> {
            /// The list names the new item; the old one is deleted (or, when
            /// the Keychain refused, left for the next operation to delete).
            case switched(SpeechServerSettings)
            /// `change` refused: nothing was switched, the new item is gone again.
            case refused(Refusal)
            /// The list can't be read, or did not take the write: nothing changed.
            case listNotSaved
            /// Cancelled before the switch: nothing changed.
            case cancelled
            /// The Keychain refused to write the new item (or the record of
            /// it could not be saved): nothing changed.
            case keychainFailed
            /// The Keychain refused to read the server's current item:
            /// nothing was written.
            case keyUnreadable
        }

        /// Write-new, switch, delete-old for server `id`'s key:
        /// 1. Refuse at once when the list can't be read or the current key
        ///    can't be read (nothing written).
        /// 2. Record the new item and the current one (`itemsToCheckKey`),
        ///    then write `key` to a new item: `<id>.<keyItem>` with a fresh
        ///    `keyItem` for a listed server; for a new entry (a fresh id) the
        ///    item named after its id, as 1.6.59 names it (`keyItem` nil).
        /// 3. Switch: `change` edits the list as saved now, given that
        ///    `keyItem` (it sets it on the entry, and may refuse); the list is
        ///    committed while not cancelled.
        /// 4. Only then delete the item the entry used before.
        /// Before the switch every failure deletes the new item again (or
        /// leaves it recorded for the next operation); the old item and the
        /// list are as they were.
        func writeKey<Refusal>(_ key: String, for id: String, isCancelled: () -> Bool,
                               _ change: (inout SpeechServerSettings, String?) -> Refusal?) -> KeySwitch<Refusal> {
            let keys = keyStore
            if store.savedListUnreadable { return .listNotSaved }
            let current = store.load().server(id: id)
            if let current, readKey(current) == .unreadable { return .keyUnreadable }
            if isCancelled() { return .cancelled }
            let item = current == nil ? nil : owner.makeKeyItem()
            let account = SpeechServer.keyAccount(id: id, keyItem: item)
            // Recorded before the Keychain is touched, so a crash from here
            // on leaves nothing the next operation does not find.
            guard record(([account] + [current?.keyAccount].compactMap { $0 }).map(RecordedItem.item)) else { return .keychainFailed }
            do {
                try keys.saveKey(key, server: account)
            } catch {
                discard(account)
                return .keychainFailed
            }
            var refusal: Refusal?
            var previous: String?
            let result = update(isCancelled: isCancelled) { settings in
                previous = settings.server(id: id)?.keyAccount
                if let refused = change(&settings, item) {
                    refusal = refused
                    return false
                }
                return settings.server(id: id)?.keyAccount == account
            }
            switch result {
            case .saved(let settings):
                changed = true
                if let previous, previous != account { retire(previous) }
                // The new item is in use now: it leaves the record.
                unrecord(.item(account))
                return .switched(settings)
            case .declined:
                discard(account)
                if let refusal { return .refused(refusal) }
                return .listNotSaved
            case .notSaved:
                discard(account)
                return .listNotSaved
            case .cancelled:
                discard(account)
                return .cancelled
            }
        }

        /// A new item the list never named: deleted, and out of the record.
        /// Only this operation ever knew it, so nothing else can be using it.
        private func discard(_ account: String) {
            guard (try? keyStore.deleteKey(server: account)) != nil else {
                owner.log("Speech servers: the Keychain refused to delete the item a cancelled or failed change wrote; it is deleted at the next change")
                return
            }
            unrecord(.item(account))
        }

        /// The item the list named before the switch: deleted now, or by the
        /// next operation when the Keychain refuses (it stays recorded).
        @discardableResult
        func retire(_ account: String) -> Bool { retire(.item(account)) }

        /// `retire` for any recorded item, the old single item too (addressed
        /// directly). True only when the item is gone; otherwise it stays
        /// recorded and the next operation deletes it.
        @discardableResult
        func retire(_ name: RecordedItem) -> Bool {
            changed = true
            guard SpeechServerWriter.delete(name, in: keyStore) else {
                _ = record([name])
                owner.log("Speech servers: the Keychain refused to delete a key no server uses any more; it is deleted at the next change")
                return false
            }
            unrecord(name)
            return true
        }

        /// Retires every item of server `id` that the list as saved now does
        /// not use: `names` (what the operation recorded for it) and every
        /// earlier item of it still in the record, a former item whose
        /// sweep the Keychain refused right before this operation too. Says
        /// what came of each, and of each one the sweep already deleted
        /// (`absent`). Each item is addressed, whatever came of the one
        /// before. Put together here, inside the operation, so a reply made
        /// from it says what this operation did and nothing older.
        ///
        /// `deleted`: items of the server this operation already deleted
        /// itself while the list still names them (Remove key: the server
        /// stays listed, its key does not). Each is said `deleted` and not
        /// addressed again.
        func retireItems(of id: String, _ names: [RecordedItem], deleted: [RecordedItem] = []) -> Retirement {
            let settings = store.load()
            var outcomes: [RecordedItem: ItemOutcome] = [:]
            for (name, gone) in swept where gone && SpeechServerWriter.belongs(name, to: id) {
                outcomes[name] = .absent
            }
            for name in deleted where SpeechServerWriter.belongs(name, to: id) {
                outcomes[name] = .deleted
            }
            var targets = names
            for name in owner.savedItems() ?? [] where SpeechServerWriter.belongs(name, to: id) && !targets.contains(name) {
                targets.append(name)
            }
            for name in targets where !deleted.contains(name) && !SpeechServerWriter.uses(settings, name) {
                if retire(name) {
                    outcomes[name] = .deleted
                } else if case .legacyItem = name {
                    outcomes[name] = .notAddressed
                } else {
                    outcomes[name] = .refused
                }
            }
            // The record after the operation: an item of the server still in
            // it may still hold the key; a record that can't be read says
            // nothing, so nothing is said to be gone.
            let left = owner.savedItems().map { saved in
                saved.contains { SpeechServerWriter.belongs($0, to: id) && !SpeechServerWriter.uses(settings, $0) }
            } ?? true
            return Retirement(items: outcomes, keyGone: !left && outcomes.values.allSatisfy(\.gone))
        }

        /// Adds `names` to the items to check, before the Keychain or the
        /// list is touched. False when the preferences did not keep it. A
        /// record this build did not write is replaced (nothing was ever
        /// deleted on its say).
        func record(_ names: [RecordedItem]) -> Bool {
            _ = keyStore
            return owner.saveItems((owner.savedItems() ?? []) + names)
        }

        private func unrecord(_ name: RecordedItem) {
            guard let names = owner.savedItems(), names.contains(name) else { return }
            _ = owner.saveItems(names.filter { $0 != name })
        }

        /// Removes the listed key and retries any recorded former accounts.
        @discardableResult
        func deleteKey(of server: SpeechServer) throws -> Retirement {
            let account = server.keyAccount
            try keyStore.deleteKey(server: account)
            changed = true
            return retireItems(of: server.id, [], deleted: [.item(account)])
        }
    }
}

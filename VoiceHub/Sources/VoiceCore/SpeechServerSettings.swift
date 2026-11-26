import Foundation
import VoiceHubControl
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Speech servers (issue #80): where speech runs, and the list of Voice Hub
// servers this Mac may send it to, in order of preference. Only the engine
// choice and each server's id, name, numeric address and port are saved
// here, in UserDefaults. API keys are never saved here; each server's key
// lives in the Keychain only (`ServerKeyStore`), under the server's id.

/// Where dictation, transcription and read-aloud run.
enum SpeechEngineLocation: String, CaseIterable, Equatable {
    /// This Mac's own downloaded models (the default, and always the backup).
    case thisMac = "this_mac"
    /// The speech servers in the list, first one first, with this Mac's
    /// models as the automatic backup.
    case servers = "servers"
}

/// One Voice Hub server in the list: one entry per server, however many
/// addresses it has (issue #80, design §1). `addresses` is empty until the
/// user types one.
///
/// Saved as one JSON object per entry in `speech.servers`. The keys are
/// exactly `SpeechServer.savedKeys`; `server_id`, `key_name`, `addresses`
/// and `last_path` are written only when they hold something an entry of
/// the earlier list (`{id, name, reported_name, host, port}`) cannot
/// express, so an unbound entry with one typed address is saved exactly as
/// that list saved it. Reading is an exact check (`init(from:)`): an
/// unknown key, a missing one, a value of another JSON type or an unknown
/// network or source makes the whole list unknown (`savedListUnreadable`).
/// A value of the right type that this build would never write (a name
/// for an address, a port out of range, a server ID that is no UUID, too
/// many networks, …) makes only that entry damaged (`isDamaged`): it keeps
/// its place and id, is never used, and is written back as it was saved.
struct SpeechServer: Codable, Equatable, Identifiable {
    static let defaultPort = 8788
    /// Same range as the server's own `network.port` setting.
    static let portRange = 1024...65535
    static let maximumNameLength = ServerIdentity.maximumLength
    /// Addresses kept per server, all sources together.
    static let maximumAddresses = 16
    /// Networks remembered in `lastPath`; the least recently used goes first.
    static let maximumNetworks = 16

    /// Lower-case UUID. Names the server's counters, and its Keychain item
    /// until a key is written by this build (`keyAccount`), so it never
    /// changes, even when the name, the addresses or the binding do.
    let id: String
    /// Which of the server's Keychain items holds its key (#103): nil is the
    /// item named after the id alone (`server-<id>`), the one 1.6.59 and
    /// earlier use. Every key this build writes goes to a new item,
    /// `server-<id>.<keyItem>` with a fresh `keyItem`, and the list is then
    /// switched to it in one write; the old item is deleted only after that
    /// (`SpeechServerWriter`). So the list always names an item that was
    /// fully written, and a key is never replaced in place.
    var keyItem: String?
    /// The name the user chose, or "" to use the server's own name.
    var name: String
    /// The name the server reported in `GET /health` at the last check, if
    /// it reports one.
    var reportedName: String?
    /// Every address this entry may use, in the order saved: what the user
    /// typed, what the server reported in `/server/info` once bound, and
    /// what was found on the network. Unique per host and source.
    var addresses: [ServerAddressRecord]
    var port: Int
    /// The server's own ID (`/server/info` → `id`), once the binding steps
    /// passed (`SpeechServerSettings.bind`). nil = unbound: a migrated
    /// entry, an older server, or not verified yet. Never set from
    /// `/health` or Bonjour alone.
    var serverID: String?
    /// The name of this Mac's key on that server (`/server/info` →
    /// `key.name`). Not a secret; set only together with `serverID`.
    var keyName: String?
    /// The host that answered last on each network this Mac was on, most
    /// recent first, at most `maximumNetworks`.
    var lastPath: [ServerNetworkPath]
    /// Set only by reading a damaged saved entry: what was saved, and the
    /// entry as it reads. nil for every entry this build makes.
    private(set) var damage: SpeechServerDamage?

    init(id: String = SpeechServer.newID(), name: String = "", reportedName: String? = nil,
         host: String = "", port: Int = SpeechServer.defaultPort) {
        self.init(id: id, name: name, reportedName: reportedName,
                  addresses: Self.defaultAddresses(host: host), port: port)
    }

    init(id: String, name: String = "", reportedName: String? = nil, addresses: [ServerAddressRecord],
         port: Int = SpeechServer.defaultPort, serverID: String? = nil, keyName: String? = nil,
         lastPath: [ServerNetworkPath] = [], keyItem: String? = nil) {
        self.id = id
        self.keyItem = keyItem
        self.name = name
        self.reportedName = reportedName
        self.addresses = addresses
        self.port = port
        self.serverID = serverID
        self.keyName = keyName
        self.lastPath = lastPath
        self.damage = nil
    }

    static func newID() -> String { UUID().uuidString.lowercased() }

    /// The account of the Keychain item that holds this server's key
    /// (`ServerKeyStore`'s `server:`): the id for an entry saved by 1.6.59
    /// or earlier, else `<id>.<keyItem>`. Every reader of the key uses this.
    var keyAccount: String { Self.keyAccount(id: id, keyItem: keyItem) }

    static func keyAccount(id: String, keyItem: String?) -> String {
        keyItem.map { "\(id).\($0)" } ?? id
    }

    /// A fresh `keyItem`: 16 lower-case hex digits.
    static func newKeyItem() -> String {
        String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(16))
    }

    /// The shape `newKeyItem` makes. Any other saved value is not this
    /// build's: the entry is damaged and its items are never touched.
    static func isKeyItem(_ value: String) -> Bool {
        value.utf8.count == 16 && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// The address older code paths and the one-address routing use until
    /// the path rules arrive (#80 PR 3): the first typed address, else the
    /// first one, else "". Setting it replaces the typed addresses with this
    /// one (or none, for ""); learned and found addresses stay.
    var host: String {
        get { Self.primaryHost(addresses) }
        set {
            guard newValue != host else { return }
            addresses.removeAll { $0.source == .typed }
            if !newValue.isEmpty {
                addresses.insert(ServerAddressRecord(host: newValue, network: .classify(newValue), source: .typed), at: 0)
            }
            let hosts = Set(addresses.map(\.host))
            lastPath.removeAll { !hosts.contains($0.host) }
        }
    }

    /// The saved entry could not be used as it was saved (see the type's
    /// note). It is never used for speech and is written back unchanged.
    var isDamaged: Bool { damage != nil }

    /// An entry of the earlier list: one typed address (or none).
    static func defaultAddresses(host: String) -> [ServerAddressRecord] {
        host.isEmpty ? [] : [ServerAddressRecord(host: host, network: .classify(host), source: .typed)]
    }

    static func primaryHost(_ addresses: [ServerAddressRecord]) -> String {
        (addresses.first { $0.source == .typed } ?? addresses.first)?.host ?? ""
    }

    /// Where to send requests, or nil while the address or port is not usable.
    var endpoint: ServerEndpoint? { ServerEndpoint(host: host, port: port) }

    /// What the UI, the counters and the transcript origin call it: the
    /// user's name, else the server's own, else its address.
    var displayName: String {
        if !name.isEmpty { return name }
        if let reportedName, !reportedName.isEmpty { return reportedName }
        if !host.isEmpty { return host }
        return L("Speech server")
    }

    var reference: SpeechServerRef { SpeechServerRef(id: id, name: displayName) }

    /// A name without surrounding spaces, line breaks or control characters,
    /// at most `maximumNameLength` characters; nil when nothing is left.
    /// Used for typed names and for names a server reports.
    static func cleanName(_ raw: String?) -> String? {
        raw.flatMap(ServerIdentity.clean)
    }

    // MARK: Saved form

    /// Every key a saved entry may hold. Any other key is another format.
    /// `key_item` (#103) is new in this build; an entry without it is the
    /// 1.6.59 format, whose key is in the item named after its id.
    static let savedKeys: Set<String> = ["id", "name", "reported_name", "host", "port",
                                         "server_id", "key_name", "addresses", "last_path", "key_item"]
    private static let requiredKeys: Set<String> = ["id", "name", "host", "port"]

    private enum CodingKeys: String, CodingKey {
        case id, name, reportedName = "reported_name", host, port
        case serverID = "server_id", keyName = "key_name", addresses, lastPath = "last_path"
        case keyItem = "key_item"
    }

    /// The exact check of one saved entry (see the type's note). Throws for
    /// anything that is not this format; returns a damaged entry for a value
    /// of the right type this build would not write.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SavedKey.self)
        try SavedKey.check(container, allowed: Self.savedKeys, required: Self.requiredKeys)
        let id = try container.decode(String.self, forKey: SavedKey("id"))
        let name = try container.decode(String.self, forKey: SavedKey("name"))
        // As the earlier list read it: absent or null.
        let reportedName = try container.decodeIfPresent(String.self, forKey: SavedKey("reported_name"))
        let savedHost = try container.decode(String.self, forKey: SavedKey("host"))
        let port = try container.decode(Int.self, forKey: SavedKey("port"))
        let serverID = try SavedKey.decodeIfPresentNotNull(String.self, container, "server_id")
        let keyName = try SavedKey.decodeIfPresentNotNull(String.self, container, "key_name")
        let addresses = try SavedKey.decodeIfPresentNotNull([ServerAddressRecord].self, container, "addresses")
        let lastPath = try SavedKey.decodeIfPresentNotNull([ServerNetworkPath].self, container, "last_path")
        let keyItem = try SavedKey.decodeIfPresentNotNull(String.self, container, "key_item")

        let cleanName = Self.cleanName(name) ?? ""
        let cleanReported = Self.cleanName(reportedName)
        // An entry of the earlier list: its one address, normalized as that
        // list read it. With `addresses`, `host` is exactly the one this
        // build writes for them.
        var entry: SpeechServer?
        if let addresses {
            if savedHost == Self.primaryHost(addresses) {
                entry = SpeechServer(id: id, name: cleanName, reportedName: cleanReported, addresses: addresses,
                                     port: port, serverID: serverID, keyName: keyName, lastPath: lastPath ?? [],
                                     keyItem: keyItem)
            }
        } else if savedHost.isEmpty || ServerAddress.normalizedHost(savedHost) != nil {
            let host = ServerAddress.normalizedHost(savedHost) ?? ""
            entry = SpeechServer(id: id, name: cleanName, reportedName: cleanReported,
                                 addresses: Self.defaultAddresses(host: host), port: port,
                                 serverID: serverID, keyName: keyName, lastPath: lastPath ?? [], keyItem: keyItem)
        }
        if let entry, entry.problem == nil {
            self = entry
            return
        }
        // Damaged: same place and id, no address, never used, saved back as is.
        var view = SpeechServer(id: id, name: cleanName, reportedName: cleanReported, addresses: [],
                                port: Self.portRange.contains(port) ? port : Self.defaultPort)
        let raw = try JSONValue(from: decoder)
        view.damage = SpeechServerDamage(raw: raw, view: view)
        self = view
    }

    func encode(to encoder: Encoder) throws {
        // A damaged entry nobody changed is written back exactly as it was read.
        if let damage, damage.view == undamaged {
            try damage.raw.encode(to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(reportedName, forKey: .reportedName)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        if addresses != Self.defaultAddresses(host: host) { try container.encode(addresses, forKey: .addresses) }
        try container.encodeIfPresent(serverID, forKey: .serverID)
        try container.encodeIfPresent(keyName, forKey: .keyName)
        if !lastPath.isEmpty { try container.encode(lastPath, forKey: .lastPath) }
        try container.encodeIfPresent(keyItem, forKey: .keyItem)
    }

    /// This entry without its damage record.
    var undamaged: SpeechServer {
        var copy = self
        copy.damage = nil
        return copy
    }

    /// Why this build would not save this entry as it is, or nil. Names and
    /// the id are checked by `SpeechServerSettingsStore.save`.
    var problem: ServerSettingsError? {
        guard Self.portRange.contains(port) else { return .invalidPort }
        if let keyItem, !Self.isKeyItem(keyItem) { return .invalidList }
        guard addresses.count <= Self.maximumAddresses else { return .invalidList }
        var seen = Set<String>()
        for address in addresses {
            guard ServerAddress.normalizedHost(address.host) == address.host else { return .invalidHost }
            guard address.network == .classify(address.host),
                  seen.insert("\(address.source.rawValue) \(address.host)").inserted else { return .invalidList }
            if let dnsName = address.dnsName {
                guard address.network == .tailscale, ServerAddressRecord.normalizedDNSName(dnsName) == dnsName else {
                    return .invalidList
                }
            }
        }
        if let serverID {
            guard ServerInfoReport.canonicalID(serverID) == serverID else { return .invalidList }
        } else {
            // Learned addresses and the key's name come only with a binding.
            guard keyName == nil, !addresses.contains(where: { $0.source == .server }) else { return .invalidList }
        }
        if let keyName, ServerInfoReport.cleanKeyName(keyName) != keyName { return .invalidList }
        guard lastPath.count <= Self.maximumNetworks else { return .invalidList }
        let hosts = Set(addresses.map(\.host))
        var networks = Set<String>()
        for path in lastPath {
            guard ServerNetworkPath.isValidFingerprint(path.fingerprint), networks.insert(path.fingerprint).inserted,
                  hosts.contains(path.host) else { return .invalidList }
        }
        return nil
    }
}

/// What a damaged saved entry held (`SpeechServer.isDamaged`), so it is
/// written back byte for byte in meaning, and the entry as it reads.
final class SpeechServerDamage: Equatable, @unchecked Sendable {
    let raw: JSONValue
    let view: SpeechServer

    init(raw: JSONValue, view: SpeechServer) {
        self.raw = raw
        self.view = view
    }

    static func == (lhs: SpeechServerDamage, rhs: SpeechServerDamage) -> Bool {
        lhs.raw == rhs.raw && lhs.view == rhs.view
    }
}

/// Which server did a request, for the counters, the transcript origin and
/// the popover's speech line. `name` is the display name at that moment.
struct SpeechServerRef: Codable, Equatable {
    let id: String
    let name: String
}

/// The saved engine choice and server list.
struct SpeechServerSettings: Equatable {
    static let maximumServers = 32

    var location: SpeechEngineLocation
    /// In order of preference: the first usable one is asked first.
    var servers: [SpeechServer]

    init(location: SpeechEngineLocation = .thisMac, servers: [SpeechServer] = []) {
        self.location = location
        self.servers = servers
    }

    /// The servers with a usable address, in order. Keys are checked
    /// separately (`ServerKeyStore.hasKey`).
    var usableServers: [SpeechServer] { servers.filter { $0.endpoint != nil } }

    /// Servers are selected and at least one has a usable address.
    var usesServers: Bool { location == .servers && !usableServers.isEmpty }

    func server(id: String) -> SpeechServer? { servers.first { $0.id == id } }

    /// Adds `server` at the end, or replaces the entry with the same id in place.
    mutating func upsert(_ server: SpeechServer) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
    }

    mutating func remove(id: String) {
        servers.removeAll { $0.id == id }
    }

    /// Moves a server `offset` places (-1: one place earlier, so it is asked
    /// sooner). Moving past either end stops there.
    mutating func move(id: String, by offset: Int) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(index + offset, 0), servers.count - 1)
        guard target != index else { return }
        let server = servers.remove(at: index)
        servers.insert(server, at: target)
    }
}

/// A validated numeric address and port of a Voice Hub server.
struct ServerEndpoint: Equatable {
    let host: String
    let port: Int

    /// nil unless `host` is a numeric IPv4/IPv6 address and `port` is in range.
    init?(host: String, port: Int) {
        guard let normalized = ServerAddress.normalizedHost(host), SpeechServer.portRange.contains(port) else { return nil }
        self.host = normalized
        self.port = port
    }

    /// `http://100.64.0.7:8788`, or `http://[2001:db8::7]:8788`.
    var baseURL: URL {
        let literal = host.contains(":") ? "[\(host)]" : host
        // A validated numeric host and an in-range port always form a URL.
        return URL(string: "http://\(literal):\(port)")!
    }
}

enum ServerSettingsError: Error, Equatable {
    /// Not a numeric IPv4/IPv6 address.
    case invalidHost
    /// Outside `SpeechServer.portRange`.
    case invalidPort
    /// An empty or repeated id, or more than `SpeechServerSettings.maximumServers`.
    case invalidList
    /// A saved server list exists that this build cannot read
    /// (`SpeechServerSettingsStore.savedListUnreadable`): nothing is saved over
    /// it. Only `resetUnreadableList()` replaces it.
    case unreadableList
    /// `commit`: the list did not read back as written; the saved list is
    /// the previous one.
    case notSaved
    /// `commit`: another thread is writing these settings; nothing was written.
    case busy
    /// `commit(_:ifSavedIs:)`: the saved settings are no longer the ones the
    /// change was made from; nothing was written.
    case changed
}

/// Reads and writes the current speech settings and ordered server list.
///
/// No lock is held across defaults writes: change observers can read again
/// on the writing thread or wait for the main queue. One thread per defaults
/// object writes; readers see the newest settings in flight, and further
/// saves are queued for that writer, which writes the newest one last.
struct SpeechServerSettingsStore {
    static let locationKey = "speech.engineLocation"
    static let serversKey = "speech.servers"
    let defaults: UserDefaults
    /// `.speechServersChanged` is posted here after every save.
    let notifications: NotificationCenter
    /// false: `save`, `commit` and `resetUnreadableList` post nothing. The
    /// one owner of the list's writes (`SpeechServerWriter`) writes through
    /// such a copy and posts `.speechServersChanged` itself, after its
    /// operation, asynchronously on the main queue, so no observer ever runs
    /// inside a write.
    var announcesSaves = true

    init(defaults: UserDefaults = .standard, notifications: NotificationCenter = .default) {
        self.defaults = defaults
        self.notifications = notifications
    }

    private static let writes = SettingsWrites()

    func load() -> SpeechServerSettings {
        switch Self.writes.read(self) {
        case .current(let settings):
            return settings
        case .saved:
            return savedSettings()
        case .write:
            writeQueued()
            // A failed initialization is not tried again in this launch.
            return load()
        }
    }

    /// Saves the engine choice and the whole list. Every host must be empty
    /// (not set yet) or numeric, every port in range, ids unique. Names are
    /// cleaned. Nothing is written when a value is invalid. While another
    /// thread writes these settings the save is queued for it and written
    /// after it, so a save is never overwritten by an older write.
    func save(_ settings: SpeechServerSettings) throws {
        // An unreadable saved list is never overwritten by a save.
        guard !savedListUnreadable else { throw ServerSettingsError.unreadableList }
        let (wanted, data) = try Self.checked(settings)
        if Self.writes.queueSave(wanted, data: data, for: self) { writeQueued() }
        if announcesSaves { notifications.post(name: .speechServersChanged, object: nil) }
    }

    /// Saves `settings` in one write of the list, so everything a binding
    /// changes (`serverID`, `addresses`, `keyName`) is saved together or not
    /// at all, and reports whether it took: the list reads back as written
    /// and the preferences store reported it saved (`synchronize()`).
    /// Otherwise it throws `notSaved` and restores the previous list and choice.
    /// Throws `busy`, writing nothing, while another thread writes these
    /// settings. Same checks as `save`.
    func commit(_ settings: SpeechServerSettings) throws {
        try commit(settings, ifSavedIs: nil)
    }

    /// `commit`, and with `base` only while the saved settings are still
    /// `base` (the list the change was made from): nothing is written and
    /// `changed` is thrown when another save came in between, so a
    /// read-modify-write never erases it. The caller reads again and redoes
    /// its change on what is saved now.
    func commit(_ settings: SpeechServerSettings, ifSavedIs base: SpeechServerSettings?) throws {
        guard !savedListUnreadable else { throw ServerSettingsError.unreadableList }
        let (wanted, data) = try Self.checked(settings)
        switch Self.writes.beginSave(wanted, data: data, ifSavedIs: base, for: self) {
        case .started: break
        case .busy: throw ServerSettingsError.busy
        case .changed: throw ServerSettingsError.changed
        }
        var result: Bool?
        writeQueued { saved, ok in if saved == data { result = ok } }
        if announcesSaves { notifications.post(name: .speechServersChanged, object: nil) }
        // Never reached by this commit's write (a newer save took its place).
        guard let result else { throw ServerSettingsError.busy }
        guard result else { throw ServerSettingsError.notSaved }
    }

    /// The settings as `save` writes them, and their bytes. Every address
    /// must be numeric, every port in range, ids unique, at most
    /// `maximumServers`, and every entry as this build saves it
    /// (`SpeechServer.problem`). Names are cleaned. A damaged entry nobody
    /// changed is written back as it was read.
    private static func checked(_ settings: SpeechServerSettings) throws -> (SpeechServerSettings, Data) {
        guard settings.servers.count <= SpeechServerSettings.maximumServers else { throw ServerSettingsError.invalidList }
        var seen = Set<String>()
        var cleaned: [SpeechServer] = []
        for var server in settings.servers {
            guard !server.id.isEmpty, server.id.count <= 64, seen.insert(server.id).inserted else {
                throw ServerSettingsError.invalidList
            }
            if let damage = server.damage, damage.view == server.undamaged {
                cleaned.append(server)
                continue
            }
            server = server.undamaged
            let trimmed = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                server.host = ""
            } else {
                guard let normalized = ServerAddress.normalizedHost(trimmed) else { throw ServerSettingsError.invalidHost }
                server.host = normalized
            }
            server.name = SpeechServer.cleanName(server.name) ?? ""
            server.reportedName = SpeechServer.cleanName(server.reportedName)
            if let problem = server.problem { throw problem }
            cleaned.append(server)
        }
        guard let data = try? JSONEncoder().encode(cleaned) else { throw ServerSettingsError.invalidList }
        return (SpeechServerSettings(location: settings.location, servers: cleaned), data)
    }

    /// A present but unrecognized list is kept byte for byte. Speech runs
    /// on This Mac and only the user's explicit Reset can replace the list.
    var savedListUnreadable: Bool {
        guard let saved = defaults.object(forKey: Self.serversKey) else { return false }
        return Self.strictList(saved as? Data) == nil
    }

    var launchNote: String? {
        guard savedListUnreadable else { return nil }
        return "Speech servers: the saved server list could not be read; it was kept unchanged, "
            + "and this Mac is used for speech"
    }

    /// Reset replaces an unreadable list with an empty list and This Mac.
    /// On a failed write or flush, put the previous list and choice back.
    /// While Reset writes, readers see the settings from before the reset;
    /// a save queued in that time is applied only if Reset succeeds.
    @discardableResult
    func resetUnreadableList() -> Bool {
        guard Self.writes.beginReset(self) else { return false }
        let done = writeReset()
        Self.writes.endReset(ok: done, for: self)
        // Ends Reset's flight: a save queued meanwhile is written now, after
        // a Reset that took; after a refused one it was dropped (`endReset`).
        writeQueued()
        if announcesSaves { notifications.post(name: .speechServersChanged, object: nil) }
        return done
    }

    /// Reset's writes, inside its flight (`resetUnreadableList`).
    private func writeReset() -> Bool {
        let empty = Data("[]".utf8)
        let previousList = defaults.object(forKey: Self.serversKey)
        let previousLocation = defaults.object(forKey: Self.locationKey)
        defaults.set(SpeechEngineLocation.thisMac.rawValue, forKey: Self.locationKey)
        defaults.set(empty, forKey: Self.serversKey)
        let done = persisted(location: .thisMac, data: empty)
        if !done {
            restore(previousList, forKey: Self.serversKey)
            restore(previousLocation, forKey: Self.locationKey)
            _ = defaults.synchronize()
        }
        return done
    }

    // MARK: Saved values

    fileprivate func savedSettings() -> SpeechServerSettings {
        // An unreadable list: This Mac, whatever the saved choice says.
        if savedListUnreadable { return SpeechServerSettings() }
        var settings = SpeechServerSettings()
        if let raw = defaults.string(forKey: Self.locationKey), let location = SpeechEngineLocation(rawValue: raw) {
            settings.location = location
        }
        settings.servers = Self.decodeServers(defaults.data(forKey: Self.serversKey))
        return settings
    }

    /// The saved list if it is this build's format, by an exact check
    /// (`SpeechServer.init(from:)`): a JSON array of at most
    /// `maximumServers` entries, each with exactly the known keys and value
    /// types. nil when it is missing, damaged, or anything else (another
    /// schema or version, a foreign object, more entries than this build
    /// saves): such a list is unknown and is kept as it is
    /// (`savedListUnreadable`). Never decided by a lenient decode alone: an
    /// unknown key is never ignored.
    static func strictList(_ data: Data?) -> [SpeechServer]? {
        guard let data, JSONValue.checkNesting(data) == .ok,
              let list = try? JSONDecoder().decode([SpeechServer].self, from: data),
              list.count <= SpeechServerSettings.maximumServers else { return nil }
        return list
    }

    /// Keep the first-run write of the empty current-format list. An existing
    /// list (including an unreadable one) is never rewritten on a read.
    fileprivate func initialSettings() -> SpeechServerSettings? {
        guard defaults.object(forKey: Self.serversKey) == nil else { return nil }
        return savedSettings()
    }

    // MARK: Writing (never under a lock)

    private func writeQueued(saved: ((Data, Bool) -> Void)? = nil) {
        while let step = Self.writes.next(self) {
            switch step {
            case .initialize(let settings):
                Self.writes.initialized(settings, ok: writeInitialList(settings), for: self)
            case .save(let settings, let data, let commit):
                let ok = commit ? writeCommit(settings, data: data) : writeSave(settings, data: data)
                Self.writes.saved(ok: ok, for: self)
                saved?(data, ok)
            }
        }
    }

    private func writeInitialList(_ settings: SpeechServerSettings) -> Bool {
        let data = Data("[]".utf8)
        defaults.set(settings.location.rawValue, forKey: Self.locationKey)
        guard defaults.string(forKey: Self.locationKey) == settings.location.rawValue else { return false }
        defaults.set(data, forKey: Self.serversKey)
        guard defaults.data(forKey: Self.serversKey) == data else {
            if defaults.object(forKey: Self.serversKey) != nil { defaults.removeObject(forKey: Self.serversKey) }
            return false
        }
        return persisted(location: settings.location, data: data)
    }

    private func writeSave(_ settings: SpeechServerSettings, data: Data) -> Bool {
        defaults.set(settings.location.rawValue, forKey: Self.locationKey)
        defaults.set(data, forKey: Self.serversKey)
        return defaults.string(forKey: Self.locationKey) == settings.location.rawValue
            && defaults.data(forKey: Self.serversKey) == data
    }

    private func writeCommit(_ settings: SpeechServerSettings, data: Data) -> Bool {
        let previousLocation = defaults.object(forKey: Self.locationKey)
        let previousList = defaults.object(forKey: Self.serversKey)
        let ok = writeSave(settings, data: data) && persisted(location: settings.location, data: data)
        if !ok {
            restore(previousList, forKey: Self.serversKey)
            restore(previousLocation, forKey: Self.locationKey)
            _ = defaults.synchronize()
        }
        return ok
    }

    /// Puts `value` back under `key` (removing the key when it had none),
    /// only if something else is saved there now.
    private func restore(_ value: Any?, forKey key: String) {
        let current = defaults.object(forKey: key)
        if let value {
            if let a = current as? Data, let b = value as? Data, a == b { return }
            if let a = current as? String, let b = value as? String, a == b { return }
            defaults.set(value, forKey: key)
        } else if current != nil {
            defaults.removeObject(forKey: key)
        }
    }

    /// Cached read-back alone does not establish a durable write.
    private func persisted(location: SpeechEngineLocation, data: Data) -> Bool {
        defaults.synchronize() && defaults.string(forKey: Self.locationKey) == location.rawValue
            && defaults.data(forKey: Self.serversKey) == data
    }

    /// A list that is not this build's format reads as empty (and, when
    /// saved, is kept: `savedListUnreadable`). A damaged entry keeps its
    /// place and id but is not usable (`SpeechServer.isDamaged`: no address);
    /// a repeated or empty id keeps only its first entry, as before.
    private static func decodeServers(_ data: Data?) -> [SpeechServer] {
        guard let decoded = strictList(data) else { return [] }
        var seen = Set<String>()
        return decoded.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }
}

/// Who writes the settings of each defaults object, and what readers see
/// meanwhile. Its lock covers only this bookkeeping and reads of saved
/// values; it is never held across a defaults write, a notification, a
/// wait for another thread, or the main queue, so nothing can deadlock on it.
private final class SettingsWrites: @unchecked Sendable {
    enum Read {
        case current(SpeechServerSettings)
        case saved
        /// This thread writes: run `next` until it returns nil.
        case write
    }

    enum Step {
        case initialize(SpeechServerSettings)
        case save(SpeechServerSettings, Data, commit: Bool)
    }

    private struct Flight {
        var view: SpeechServerSettings
        var initial: SpeechServerSettings?
        var save: (settings: SpeechServerSettings, data: Data, commit: Bool)?
    }

    private let lock = NSLock()
    private var flights: [ObjectIdentifier: Flight] = [:]
    /// Failed first-run initialization is not retried until the next launch.
    /// The in-memory view remains usable until the next successful save.
    private var failed: [ObjectIdentifier: SpeechServerSettings] = [:]
    /// Every defaults object seen here stays alive, so no identifier is reused.
    private var seen: [ObjectIdentifier: UserDefaults] = [:]

    private func identity(_ store: SpeechServerSettingsStore) -> ObjectIdentifier {
        let id = ObjectIdentifier(store.defaults)
        seen[id] = store.defaults
        return id
    }

    func read(_ store: SpeechServerSettingsStore) -> Read {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        if let flight = flights[id] { return .current(flight.view) }
        if let earlier = failed[id] { return .current(earlier) }
        guard let initial = store.initialSettings() else { return .saved }
        flights[id] = Flight(view: initial, initial: initial)
        return .write
    }

    /// Queues `settings` for the thread already writing (false), or makes the
    /// caller the writer (true).
    func queueSave(_ settings: SpeechServerSettings, data: Data, for store: SpeechServerSettingsStore) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        if var flight = flights[id] {
            flight.save = (settings, data, false)
            flight.view = settings
            flights[id] = flight
            return false
        }
        beginSave(settings, data: data, commit: false, store, id)
        return true
    }

    enum Begin { case started, busy, changed }

    /// As `queueSave`, but while another thread writes, nothing is queued
    /// (`busy`): `commit` must know whether its own write took. With `base`,
    /// also only while the settings a read gets now are still `base`
    /// (compared under the same lock that starts the write, so no other save
    /// can come between the two); else `changed`.
    func beginSave(_ settings: SpeechServerSettings, data: Data, ifSavedIs base: SpeechServerSettings?,
                   for store: SpeechServerSettingsStore) -> Begin {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        guard flights[id] == nil else { return .busy }
        if let base {
            let current = failed[id] ?? (store.initialSettings() == nil ? store.savedSettings() : nil)
            guard current == base else { return .changed }
        }
        beginSave(settings, data: data, commit: true, store, id)
        return .started
    }

    /// While Reset writes, reads see its previous view, a save is queued,
    /// and a commit is busy. An absent or readable list cannot be reset.
    func beginReset(_ store: SpeechServerSettingsStore) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        guard flights[id] == nil, store.savedListUnreadable else { return false }
        let view = failed[id] ?? store.savedSettings()
        flights[id] = Flight(view: view)
        return true
    }

    /// Reset's writes are over. A save queued meanwhile is kept for `next`
    /// only after a Reset that took: after a refused one the list put back
    /// is one this build cannot read, which no save replaces.
    func endReset(ok: Bool, for store: SpeechServerSettingsStore) {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        if !ok { flights[id]?.save = nil }
    }

    /// Caller holds `lock`; no flight for `id`.
    private func beginSave(_ settings: SpeechServerSettings, data: Data, commit: Bool,
                           _ store: SpeechServerSettingsStore, _ id: ObjectIdentifier) {
        let initial = failed[id] == nil ? store.initialSettings() : nil
        flights[id] = Flight(view: settings, initial: initial, save: (settings, data, commit))
    }

    /// Initialize if needed, then write the newest queued save. When the
    /// writer is done, readers go back to the saved values.
    func next(_ store: SpeechServerSettingsStore) -> Step? {
        lock.lock(); defer { lock.unlock() }
        let id = identity(store)
        guard var flight = flights[id] else { return nil }
        if let initial = flight.initial {
            flight.initial = nil
            flights[id] = flight
            return .initialize(initial)
        }
        if let save = flight.save {
            flight.save = nil
            flights[id] = flight
            return .save(save.settings, save.data, commit: save.commit)
        }
        flights[id] = nil
        return nil
    }

    func initialized(_ settings: SpeechServerSettings, ok: Bool, for store: SpeechServerSettingsStore) {
        lock.lock(); defer { lock.unlock() }
        failed[identity(store)] = ok ? nil : settings
    }

    func saved(ok: Bool, for store: SpeechServerSettingsStore) {
        lock.lock(); defer { lock.unlock() }
        if ok { failed[identity(store)] = nil }
    }
}

extension Notification.Name {
    /// Posted by `SpeechServerSettingsStore.save` after the saved settings change
    /// (UserDefaults' own change notification is not posted on every platform).
    static let speechServersChanged = Notification.Name("VoiceHub.speechServersChanged")
}

import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// Settings > Models > Speech engine (issues #54, #80, #96): the engine
/// choice, the list of speech servers in order (each with its own light),
/// and the add/edit form: name, address, port and a one-time pairing code
/// (or, for older servers and scripts, a pasted key), Connect. A
/// `voicehub://pair` link fills the form in; nothing is sent until Connect.
///
/// Call it from the main thread. The only network work is Connect's probe
/// (`ServerProbe`), which runs on a background queue and is bounded by the
/// client's time limits, so a dead server never blocks the pane. Every save
/// of the list (UserDefaults) or a token (the Keychain) is handed to the
/// list's one owner (`SpeechServerWriter.enqueue`): the pane never waits for
/// it, and shows what it came to when the answer arrives on the main queue
/// (`isSaving` meanwhile). The typed token is held only until Connect and is
/// never logged.
///
/// Change notifications are sent by hand (no `@Published`) so the same code
/// runs in the Linux test package, where Combine does not exist.
final class SpeechServersModel {
    /// One server in the list as the pane shows it.
    struct Row: Equatable, Identifiable {
        var server: SpeechServer
        var hasKey: Bool
        var light: ServerLight
        var id: String { server.id }
    }

    /// The saved engine choice. Change it with `setLocation(_:)`.
    private(set) var location: SpeechEngineLocation { willSet { changed() } }
    /// The saved servers in order, first asked first.
    private(set) var rows: [Row] { willSet { changed() } }
    /// The saved server list could not be read (`SpeechServerSettingsStore.savedListUnreadable`).
    /// It is kept as it is, speech runs on This Mac, nothing can be added or
    /// changed, and only `resetList()` replaces it.
    private(set) var listUnreadable: Bool { willSet { changed() } }

    /// The add/edit form is open: for a new server (`editingID` nil) or for
    /// the server with that id.
    private(set) var isEditing = false { willSet { changed() } }
    private(set) var editingID: String? { willSet { changed() } }
    var nameText = "" { willSet { changed() } didSet { clearFormError() } }
    var hostText = "" { willSet { changed() } didSet { clearFormError() } }
    var portText = String(SpeechServer.defaultPort) { willSet { changed() } didSet { clearFormError() } }
    /// A new token typed into the masked field; "" keeps the saved one.
    var keyText = "" { willSet { changed() } didSet { clearFormError() } }
    private(set) var formError: ServerFormError? { willSet { changed() } }

    // MARK: Pairing code (#96)

    /// How Connect proves this Mac to the server: a pairing code (new
    /// servers, Pair again…) or a pasted key (Use a key instead…, Edit).
    enum AddMethod: Equatable { case code, key }
    private(set) var addMethod = AddMethod.code { willSet { changed() } }
    /// The code typed in (`K7QM-2XFD`). Sent once, then cleared.
    var codeText = "" { willSet { changed() } didSet { clearPairMessage() } }
    /// The form was opened from this link (B4l): its code is never shown.
    private(set) var link: ServerPairingLink? { willSet { changed() } }
    /// A link was opened that can't be used (B4l, last line).
    private(set) var linkUnusable = false { willSet { changed() } }
    /// Pair again…: the entry whose key the new code replaces.
    private(set) var pairingAgainID: String? { willSet { changed() } }
    /// The server is already in the list as this entry; the next Connect
    /// pairs it again (B4l "already added").
    private(set) var confirmReplaceID: String? { willSet { changed() } }
    /// A code is being exchanged (Connect is disabled).
    private(set) var isPairing = false { willSet { changed() } }
    /// One Connect with a code, or one save of a held key. Cancel (or any
    /// other change of the form) cancels it: the work in the background
    /// stops before it sends the code or saves anything, and whatever it
    /// still reports is dropped, never shown in another form's words.
    private final class PairingOperation {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }
    /// The operation whose answer the form is waiting for; nil when none.
    private var pairingOperation: PairingOperation?
    /// What the last Connect with a code came to (B5, B7), in words.
    private(set) var pairMessage: String? { willSet { changed() } }
    /// A key the server gave that the Keychain or the list refused (B7):
    /// memory only, for one more Connect. Cancel drops it.
    private var pendingPairing: PendingPairing? { willSet { changed() } }
    /// Shown under the list after the form closed (B7's Cancel).
    private(set) var notice: String? { willSet { changed() } }
    /// This Mac's name for `voice-hub --yes pair <name>` (key-name safe).
    let thisMacName: String

    /// The name of the key the next code makes: for a new device this Mac's
    /// name; to replace a saved server's key, that key's own name on the
    /// server (`keyName`, as the server said it), because the server replaces
    /// by name: a different name would make a second key and leave the
    /// original one working. This Mac's name only when the saved key's name
    /// is not known.
    var pairKeyName: String {
        if let id = pairingAgainID ?? confirmReplaceID, let saved = row(id)?.server.keyName, !saved.isEmpty { return saved }
        return thisMacName
    }

    /// The command to run on the server: `voice-hub --yes pair my-macbook`.
    /// Handing out a code needs `--yes` (#101); the same `--yes` lets a name
    /// that is already paired be paired again, and older servers accept it too.
    var pairCommand: String {
        "voice-hub --yes pair " + pairKeyName
    }

    /// The server the form is about, for the words around it.
    var pairServerName: String {
        if let id = pairingAgainID ?? confirmReplaceID, let row = row(id) { return row.server.displayName }
        if let link { return link.name ?? link.addresses.first ?? L("the server") }
        if let found = pickedForAddress { return found.name }
        let host = hostText.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? L("the server") : host
    }

    /// A key is waiting in memory for another try (B7).
    var hasPendingKey: Bool { pendingPairing != nil }

    // MARK: Found on this network (#96, B1–B3)

    /// One server found while the Add form is open.
    struct FoundRow: Equatable, Identifiable {
        var server: FoundServer
        /// The entry this server is already bound to ("Already added").
        var addedID: String?
        var id: String { server.serverID }
    }

    /// Servers found on this network, while the Add form for a new server is open.
    private(set) var found: [FoundRow] = [] { willSet { changed() } }
    /// nil while not looking.
    private(set) var browseState: ServerBrowseState? { willSet { changed() } }
    /// Looked for long enough that an empty list means nothing is there (B2).
    private(set) var lookedLongEnough = false { willSet { changed() } }
    /// The found server picked with Add: the code goes only to its `id`.
    private(set) var picked: FoundServer? { willSet { changed() } }
    private let makeBrowser: (() -> ServerBrowsing)?
    private var browser: ServerBrowsing?
    private var browseGeneration = 0

    private let store: SpeechServerSettingsStore
    private let keyStore: ServerKeyStore
    private let makeService: (ServerEndpoint, String) -> SpeechServerService
    private let dial: SpeechServerPaths.Dial
    /// The router's path round, for Check (`probe`).
    private let paths: SpeechServerPaths
    private let forgetCounts: (String) -> Void
    private let work: DispatchQueue

    /// Probes of different servers run side by side: a server that hangs
    /// until its own client timeout must not hold another server's light at
    /// Checking. Probes start only for listed servers (at most
    /// `maximumServers`), and each is bounded by the client's own time
    /// limits, so the pool stays small.
    static func defaultProbeQueue() -> DispatchQueue {
        DispatchQueue(label: "voicehub.speech-servers-settings", qos: .userInitiated, attributes: .concurrent)
    }
    /// Per server: bumped by every probe, every edit and every switch to
    /// This Mac; a late answer from an older probe is dropped.
    private var generations: [String: Int] = [:]
    /// RenderCheck fixture: never saves, never probes.
    private var isFixture = false

    init(store: SpeechServerSettingsStore, keyStore: ServerKeyStore,
         makeService: @escaping (ServerEndpoint, String) -> SpeechServerService = { SpeechServerClient(endpoint: $0, key: $1) },
         dial: @escaping SpeechServerPaths.Dial = SpeechServerPaths.clientDial,
         thisMacName: String = ThisMacPairingName.fallback,
         makeBrowser: (() -> ServerBrowsing)? = nil,
         forgetCounts: @escaping (String) -> Void = { _ in },
         work: DispatchQueue = SpeechServersModel.defaultProbeQueue(),
         // Unknown network: every address is tried, Tailscale included.
         environment: @escaping () -> SpeechServerPaths.Environment = { .init(fingerprint: nil, hasTailscale: true) },
         // Check's path round; nil: one over `store` with `dial` and `environment`.
         paths: SpeechServerPaths? = nil) {
        self.store = store
        self.keyStore = keyStore
        self.makeService = makeService
        self.dial = dial
        self.paths = paths ?? SpeechServersModel.checkPaths(store: store, keyStore: keyStore, dial: dial, environment: environment)
        self.thisMacName = thisMacName
        self.makeBrowser = makeBrowser
        self.forgetCounts = forgetCounts
        self.work = work
        let settings = store.load()
        listUnreadable = store.savedListUnreadable
        location = settings.location
        rows = settings.servers.map { server in
            let hasKey = keyStore.hasKey(server: server.keyAccount)
            return Row(server: server, hasKey: hasKey, light: Self.restingLight(server, hasKey: hasKey))
        }
        // `voice-hub servers …` (#103) changes the same saved list through the
        // control channel, off the main thread: the open pane shows it too.
        listObserver = store.notifications.addObserver(forName: .speechServersChanged, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.async { self?.savedListChanged() }
        }
    }

    deinit {
        if let listObserver { store.notifications.removeObserver(listObserver) }
    }

    private var listObserver: NSObjectProtocol?

    /// The saved list changed. Only a change this pane does not show yet
    /// (another server, another order, a key added or removed, the engine
    /// choice) reloads the rows; the pane's own saves already did. A form or
    /// detail about a server that is gone now closes, so Connect can never
    /// bring a removed server back or make a new one in its place.
    private func savedListChanged() {
        guard !isFixture else { return }
        refreshListState()
        let settings = store.load()
        let keys = settings.servers.map { keyStore.hasKey(server: $0.keyAccount) }
        guard settings.servers != rows.map(\.server) || keys != rows.map(\.hasKey) || settings.location != location else {
            return
        }
        if location != settings.location { location = settings.location }
        reloadRows(settings)
        if let id = editingID, settings.server(id: id) == nil { cancelEditing() }
        if let id = detailID, settings.server(id: id) == nil { closeDetail() }
    }

    var isChecking: Bool { rows.contains { $0.light == .checking } }

    func row(_ id: String) -> Row? { rows.first { $0.id == id } }

    /// The server being edited still has a saved token (the field may stay empty).
    var editingHasSavedKey: Bool { editingID.flatMap(row)?.hasKey ?? false }

    /// The list is full: Add is disabled.
    var canAdd: Bool { rows.count < SpeechServerSettings.maximumServers }

    // MARK: Opening Settings

    /// Settings > Models appeared: re-read what is saved (each token's
    /// presence only, not the token) and check every set-up server once
    /// while the servers are selected.
    func open() {
        guard !isFixture else { return }
        let settings = store.load()
        refreshListState()
        if location != settings.location { location = settings.location }
        reloadRows(settings)
        guard settings.location == .servers else { return }
        for row in rows where row.light != .checking && row.server.endpoint != nil && row.hasKey {
            check(row.id)
        }
    }

    /// The engine choice is saved at once; the list and tokens are not
    /// touched. Choosing the servers checks those already set up.
    func setLocation(_ new: SpeechEngineLocation) {
        // An unreadable list stays as it is and speech stays on This Mac.
        guard !listUnreadable else { return }
        guard new != location else { return }
        location = new
        guard !isFixture else { return }
        // The rows follow the choice at once; the save follows (the owner's turn).
        reloadRows(SpeechServerSettings(location: new, servers: rows.map(\.server)))
        let edits = edits
        write({ edits.setLocation(new, in: $0) }) { [weak self] result in
            guard let self else { return }
            // Not saved: the pane shows the saved choice again.
            if !result.saved, self.location != result.settings.location { self.location = result.settings.location }
            self.reloadRows(result.settings)
        }
        if new == .servers {
            for row in rows where row.server.endpoint != nil && row.hasKey { check(row.id) }
        }
    }

    // MARK: The form

    /// Opens the form for a new server: empty, default port.
    func startAdding() {
        guard !listUnreadable else { return }
        guard canAdd || isFixture else { formError = .tooManyServers; return }
        resetPairing()
        editingID = nil
        fillForm(name: "", host: "", port: SpeechServer.defaultPort)
        addMethod = .code
        isEditing = true
        startBrowsing()
    }

    /// Add on a server found on this network (B1 → B4): its address and port
    /// fill the form, and the code will go only to the server it says it is.
    func pick(_ id: String) {
        guard let row = found.first(where: { $0.id == id }), row.addedID == nil,
              let host = row.server.host, let port = row.server.port else { return }
        picked = row.server
        hostText = host
        portText = String(port)
        addMethod = .code
        pairMessage = nil
    }

    /// The picked server, while the address in the form is still its own.
    private var pickedForAddress: FoundServer? {
        guard let picked, let host = picked.host, ServerAddress.normalizedHost(hostText) == host,
              Int(portText.trimmingCharacters(in: .whitespaces)) == picked.port else { return nil }
        return picked
    }

    private func startBrowsing() {
        guard !isFixture, browser == nil, let makeBrowser else { return }
        let browser = makeBrowser()
        self.browser = browser
        browseGeneration += 1
        let generation = browseGeneration
        browseState = .looking
        lookedLongEnough = false
        browser.start { [weak self] servers, state in
            DispatchQueue.main.async {
                guard let self, self.browseGeneration == generation else { return }
                self.showFound(servers, state: state)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.browseGeneration == generation else { return }
            self.lookedLongEnough = true
        }
    }

    private func stopBrowsing() {
        browser?.stop()
        browser = nil
        browseGeneration += 1
        if browseState != nil { browseState = nil }
        if !found.isEmpty { found = [] }
        picked = nil
    }

    private func showFound(_ servers: [FoundServer], state: ServerBrowseState) {
        let rows = Self.foundRows(servers, in: store.load())
        if rows != found { found = rows }
        if browseState != state { browseState = state }
    }

    /// Each found server, and the entry it is already bound to ("Already added").
    static func foundRows(_ servers: [FoundServer], in settings: SpeechServerSettings) -> [FoundRow] {
        servers.map { FoundRow(server: $0, addedID: settings.entry(boundTo: $0.serverID)?.id) }
    }

    /// The form for a key instead of a code (B4k): older servers, and keys
    /// made with `voice-hub keys create`.
    func useKeyInstead() {
        guard link == nil else { return }
        addMethod = .key
        codeText = ""
        pairMessage = nil
    }

    /// Back to the pairing code (B4).
    func usePairingCode() {
        addMethod = .code
        keyText = ""
        formError = nil
    }

    /// A `voicehub://pair` link was opened (B4l). Only fills in the form:
    /// nothing is sent until Connect. A link that can't be used says so.
    func openLink(_ url: URL) {
        guard !listUnreadable else { return }
        resetPairing()
        editingID = nil
        fillForm(name: "", host: "", port: SpeechServer.defaultPort)
        addMethod = .code
        if let parsed = ServerPairingLink.parse(url) {
            guard canAdd || isFixture else { formError = .tooManyServers; return }
            link = parsed
        } else {
            linkUnusable = true
        }
        isEditing = true
    }

    /// Pair again… on a saved server (C1, C4, C8): a new code from the
    /// server replaces this entry's key in its own Keychain item.
    func startPairingAgain(_ id: String) {
        guard !listUnreadable, let row = row(id), !row.server.isDamaged else { return }
        resetPairing()
        editingID = id
        pairingAgainID = id
        fillForm(name: row.server.name, host: row.server.host, port: row.server.port)
        addMethod = .code
        isEditing = true
    }

    /// Opens the form for a saved server. The token field stays empty: the
    /// saved token is never read back.
    func startEditing(_ id: String) {
        guard let row = row(id) else { return }
        resetPairing()
        editingID = id
        fillForm(name: row.server.name, host: row.server.host, port: row.server.port)
        addMethod = .key
        isEditing = true
    }

    func cancelEditing() {
        if let pending = pendingPairing {
            // B7: the server made a key this Mac didn't keep.
            let name = pending.keyName ?? thisMacName
            notice = L("%@ made a key for %@ that this Mac didn't keep. Remove it there: voice-hub --yes keys revoke %@",
                       pairServerName, name, name)
        }
        isEditing = false
        editingID = nil
        keyText = ""
        formError = nil
        resetPairing()
    }

    /// Drops everything about a code: the typed code, a link, a key held
    /// for another try, the words shown.
    private func resetPairing() {
        stopBrowsing()
        codeText = ""
        link = nil
        linkUnusable = false
        pairingAgainID = nil
        confirmReplaceID = nil
        pendingPairing = nil
        pairMessage = nil
        // What is still running for the form that goes: it stops before it
        // sends the code or saves, and its answer is dropped.
        pairingOperation?.cancel()
        pairingOperation = nil
        isPairing = false
    }

    /// Checks the whole form, saves the server (name, address, port, its new
    /// token if one was typed), selects the speech servers, then probes the
    /// server in the background. Nothing is saved when a value is wrong.
    func connect() {
        guard !isFixture, !listUnreadable else { return }
        notice = nil
        if addMethod == .code || link != nil {
            connectWithCode()
            return
        }
        guard !isPairing else { return }
        formError = nil
        let editing = editingID.flatMap(row)
        if editing == nil, !canAdd { formError = .tooManyServers; return }
        let form = ServerForm(name: nameText, host: hostText, port: portText, key: keyText)
        let hasSavedKey = editing?.hasKey ?? false
        // A wrong value is shown at once; nothing is handed over for it.
        if case .failure(let error) = form.check(hasSavedKey: hasSavedKey) {
            if error == .invalidKey { keyText = "" } // a token that can never work is not kept on screen
            formError = error
            return
        }
        // Cancel (or any other change of the form) cancels the save: it
        // never reaches the switch, and its answer is dropped.
        let operation = PairingOperation()
        pairingOperation = operation
        isPairing = true
        let edits = edits
        let server = editing?.server
        write({ edits.save(form, editing: server, hasSavedKey: hasSavedKey, isCancelled: { operation.isCancelled }, in: $0) }) {
            [weak self] result in
            self?.finishSave(result, of: operation)
        }
    }

    /// What a Connect with a key came to (`connect`), for the form that
    /// asked; a form that was cancelled or replaced meanwhile only sees the
    /// rows again.
    private func finishSave(_ result: SpeechServerEdits.KeySave, of operation: PairingOperation) {
        guard pairingOperation === operation, !operation.isCancelled else {
            reloadRows(store.load())
            return
        }
        pairingOperation = nil
        isPairing = false
        switch result {
        case .invalid(let error):
            if error == .invalidKey { keyText = "" }
            formError = error
        case .keychainFailed, .keyUnreadable:
            // Nothing was saved; the form stays as it is.
            formError = .keychainFailed
        case .listNotSaved:
            // The list refused the write: nothing was saved, the new key's item is gone again.
            keyText = ""
            formError = .invalidHost // unreachable: the form is already checked
        case .gone, .cancelled:
            // The server was removed while the form was open (`gone`; it is
            // not brought back), or the save was cancelled.
            keyText = ""
            cancelEditing()
            reloadRows(store.load())
        case .saved(let saved, let settings):
            keyText = ""
            location = .servers
            isEditing = false
            editingID = nil
            resetPairing()
            reloadRows(settings)
            check(saved.id)
        }
    }

    // MARK: Server detail (C, D; #80 PR 4)

    /// The server whose detail is open (the row's ›), if any.
    private(set) var detailID: String? { willSet { changed() } }
    /// What the last Rename / Add an address / Remove address came to.
    private(set) var detailMessage: String? { willSet { changed() } }
    private(set) var detailBusy = false { willSet { changed() } }

    func toggleDetail(_ id: String) {
        detailMessage = nil
        detailID = detailID == id ? nil : id
    }

    func closeDetail() {
        detailMessage = nil
        if detailID != nil { detailID = nil }
    }

    /// RenderCheck: a window-less render shows no sheets, so a fixture shows
    /// the Add form and the detail inline instead.
    var rendersInline: Bool { isFixture }

    /// D: the name on this Mac ("" = the server's own). Only `name` changes;
    /// a failed save leaves the old name (D4) and says so.
    func rename(_ id: String, to raw: String) {
        guard !isFixture, !listUnreadable else { return }
        let edits = edits
        write({ edits.rename(id, to: raw, in: $0) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .gone:
                self.detailMessage = L("The saved server list can't be read any more. Nothing was changed.")
            case .tooLong:
                self.detailMessage = L("Too long: at most %lld characters.", SpeechServer.maximumNameLength)
            case .notSaved(let old):
                self.detailMessage = L("Couldn't save the name. It stays %@.", old)
            case .renamed:
                self.detailMessage = nil
                self.reloadRows(self.store.load())
            }
        }
    }

    /// C1 "Add an address…": the address must answer as this server and
    /// accept its key (`SpeechServerConnect.addAddress`). Runs in the background.
    func addAddress(_ raw: String, to id: String) {
        guard !isFixture, !listUnreadable, !detailBusy, let row = row(id) else { return }
        guard row.server.serverID != nil else {
            detailMessage = L("Voice Hub on %@ doesn't report its addresses yet, so no other address can be added. Update Voice Hub there.",
                              row.server.displayName)
            return
        }
        let connect = SpeechServerConnect(store: store, keyStore: keyStore, dial: dial)
        let name = row.server.displayName
        detailBusy = true
        detailMessage = L("Checking %@…", raw)
        work.async { [weak self] in
            let outcome = connect.addAddress(host: raw, to: id)
            DispatchQueue.main.async {
                guard let self else { return }
                self.detailBusy = false
                switch outcome {
                case .joined:
                    self.detailMessage = nil
                    self.reloadRows(self.store.load())
                case .refused(let reason):
                    self.detailMessage = Self.refusalWords(reason, server: name, address: raw)
                case .notSaved:
                    self.detailMessage = L("Couldn't save the address. Nothing was changed.")
                default:
                    self.detailMessage = L("Use the numeric IP address, like 100.64.0.7. Names don't work.")
                }
            }
        }
    }

    /// C1 [Remove] on a typed address. Learned addresses are only replaced by learning.
    func removeTypedAddress(_ host: String, from id: String) {
        guard !isFixture, !listUnreadable else { return }
        let edits = edits
        write({ edits.removeTypedAddress(host, from: id, in: $0) }) { [weak self] result in
            guard let self else { return }
            switch result {
            // The last address stays: without it the server can't be reached.
            case .gone, .lastAddress, .notTyped:
                return
            case .notSaved:
                self.detailMessage = L("Couldn't remove the address. Nothing was changed.")
            case .removed:
                self.detailMessage = nil
                self.reloadRows(self.store.load())
            }
        }
    }

    // MARK: Connect with a code (#96)

    /// Exchanges the code in the background (`SpeechServerConnect.pair`),
    /// or saves a key held after a Keychain refusal again (no request).
    private func connectWithCode() {
        guard !isPairing, !linkUnusable else { return }
        formError = nil
        let replacing = pairingAgainID ?? confirmReplaceID
        let connect = SpeechServerConnect(store: store, keyStore: keyStore, dial: dial)
        let name = nameText
        let operation = PairingOperation()
        let isCancelled = { operation.isCancelled }
        let job: () -> ServerPairOutcome
        if let pending = pendingPairing {
            job = { connect.save(pending, isCancelled: isCancelled) }
        } else {
            let target: SpeechServerConnect.PairTarget
            let code: String
            if let link {
                target = .init(link: link)
                code = link.code
            } else if let id = pairingAgainID, let entry = row(id)?.server {
                target = .init(entry: entry)
                code = codeText
            } else {
                switch SpeechServerConnect.PairTarget.typed(host: hostText, port: portText, found: pickedForAddress) {
                case .failure(let error):
                    formError = error
                    return
                case .success(let typed):
                    target = typed
                }
                code = codeText
            }
            guard PairingWindow.normalized(code) != nil else {
                pairMessage = L("Type the 8-character code that %@ shows.", pairCommand)
                return
            }
            job = { connect.pair(target, code: code, name: name, replacing: replacing, isCancelled: isCancelled) }
        }
        pairingOperation = operation
        isPairing = true
        pairMessage = L("Checking %@…", pairServerName)
        work.async { [weak self] in
            let outcome = job()
            DispatchQueue.main.async { self?.finishPairing(outcome, of: operation) }
        }
    }

    /// An answer of `operation`. Only the operation the form is waiting for
    /// (not cancelled, not replaced by another Connect or another form) may
    /// change the form; an older one is only told to the person.
    private func finishPairing(_ outcome: ServerPairOutcome, of operation: PairingOperation) {
        guard pairingOperation === operation, !operation.isCancelled else {
            // Cancelled meanwhile: nothing of the form changes. What was
            // saved still shows, a key that could not be kept (or that was
            // made after the code was sent) is still named.
            switch outcome {
            case .added, .pairedAgain: reloadRows(store.load())
            case .notSaved(let pending):
                keyNotKeptNotice(pending.keyName)
            case .abandoned(let keyName):
                keyNotKeptNotice(keyName)
            default: break
            }
            return
        }
        pairingOperation = nil
        isPairing = false
        let server = pairServerName
        switch outcome {
        case .added(let id), .pairedAgain(let id):
            codeText = ""
            // The speech servers were selected in the same write.
            let settings = store.load()
            location = settings.location
            isEditing = false
            editingID = nil
            resetPairing()
            reloadRows(settings)
            check(id)
        case .alreadyAdded(let id):
            confirmReplaceID = id
            pairMessage = L("%@ is already added. Pair it again? Its key on this Mac is replaced.", row(id)?.server.displayName ?? server)
        case .wrongCode(let left):
            codeText = ""
            if let left, left > 0 {
                pairMessage = L("Wrong code. %lld tries left.", left)
            } else {
                pairMessage = L("Wrong code. That code is closed now. On %@ run %@ again.", server, pairCommand)
            }
        case .codeClosed:
            codeText = ""
            pairMessage = L("That code was used or has expired. On %@ run %@ again.", server, pairCommand)
        case .notWaiting:
            pairMessage = L("%@ isn't waiting for a device. On %@ run: %@", server, server, pairCommand)
        case .olderServer:
            pairMessage = L("%@ runs an older Voice Hub without pairing codes. Update it, or use a key instead.", server)
        case .unfinished:
            codeText = ""
            pairMessage = L("Pairing didn't finish: %@ may have made the key, but this Mac didn't get it. Nothing was added. On %@ run: voice-hub --yes pair %@",
                            server, server, pairKeyName)
        case .cancelled, .abandoned:
            break // only reached for an operation that was cancelled: `finishPairing` ignores those
        case .refused(let reason):
            pairMessage = Self.refusalWords(reason, server: server, address: link?.addresses.first ?? hostText)
        case .notSaved(let pending):
            pendingPairing = pending
            pairMessage = L("Couldn't save the key in this Mac's Keychain. Nothing was added. Connect tries again.")
        case .keyUnreadable:
            // Nothing was sent: the code still works.
            formError = .keychainFailed
        case .sameServer(let other):
            pairMessage = L("This server is already in the list as %@. Nothing was added.", row(other)?.server.displayName ?? server)
        case .invalid:
            pairMessage = L("Check the address and port. Nothing was sent.")
        }
    }

    /// B7: the server made a key this Mac didn't keep, and how to remove it there.
    private func keyNotKeptNotice(_ keyName: String?) {
        let name = keyName ?? thisMacName
        notice = L("%@ made a key for %@ that this Mac didn't keep. Remove it there: voice-hub --yes keys revoke %@",
                   L("the server"), name, name)
    }

    /// Remove's question: the revoke command names the key only by the name
    /// the server gave for the key this entry uses now (`keyName`); when that
    /// is not known it names no key (never this Mac's name as a guess, never
    /// the name of a key this one replaced) and says how to find it.
    static func removeWarning(_ server: SpeechServer) -> String {
        if let name = server.keyName, !name.isEmpty {
            return L("This Mac forgets its key. To stop the key working, also run on %@: voice-hub keys revoke %@ --yes",
                     server.displayName, name)
        }
        return L("This Mac forgets its key. Its name on %@ is not known here: to stop the key working, find it there with voice-hub keys list, then run voice-hub keys revoke <name> --yes",
                 server.displayName)
    }

    /// B5's words for a server that was not reached as the right one.
    static func refusalWords(_ reason: ServerPathReason, server: String, address: String) -> String {
        switch reason {
        case .networkClosed(let network, _):
            return network == .tailscale
                ? L("Tailscale sharing is off on %@. On %@ run: voice-hub --yes network tailscale on", server, server)
                : L("Local network sharing is off on %@. On %@ run: voice-hub --yes network lan on", server, server)
        case .otherDevice:
            return L("A different device answers at %@. Nothing was added.", address)
        case .unverified:
            return L("Can't confirm %@: it answered, but not as the server this code belongs to. Nothing was added.", server)
        case .blockedHere:
            return L("This Mac refused to connect over plain HTTP. Nothing was sent.")
        case .tailscaleOffHere:
            return L("No answer from %@. Check the address, or that Tailscale is on.", address)
        case .unreachable, .keyRefused:
            return L("No answer from %@. Check the address. A server with no paired device stays closed until voice-hub pair runs there.", address)
        }
    }

    private func clearPairMessage() {
        if pairMessage != nil, !isPairing { pairMessage = nil }
    }

    // MARK: Rows

    /// The user's choice to discard the saved list this build could not read
    /// (the only path that replaces it): an empty list, This Mac. The old
    /// single-server values and key are not touched.
    func resetList() {
        guard !isFixture, listUnreadable else { return }
        write({ $0.resetUnreadableList() }) { [weak self] _ in
            guard let self else { return }
            let settings = self.store.load()
            self.refreshListState()
            self.location = settings.location
            self.reloadRows(settings)
        }
    }

    private func refreshListState() {
        let unreadable = store.savedListUnreadable
        if listUnreadable != unreadable { listUnreadable = unreadable }
    }

    /// Probes one saved server again (its light shows the answer).
    func recheck(_ id: String) {
        guard !isFixture, let row = row(id), row.light != .checking else { return }
        if row.server.endpoint != nil, row.hasKey {
            check(id)
        } else {
            setLight(.notSetUp, for: id)
        }
    }

    /// Moves a server one place up (`-1`) or down (`1`) in the order.
    func move(_ id: String, by offset: Int) {
        guard !isFixture else { return }
        let edits = edits
        write({ edits.move(id, by: offset, in: $0) }) { [weak self] result in
            self?.reloadRows(result.settings)
        }
    }

    /// Removes the server, then its token (a token the Keychain refuses to
    /// delete is no longer used and goes at the next change). Nothing is
    /// removed when the list refuses the write.
    func remove(_ id: String) {
        guard !isFixture else { return }
        let edits = edits
        let name = row(id)?.server.displayName ?? L("the server")
        write({ edits.remove(id, in: $0) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .notSaved:
                self.notice = L("Couldn't remove %@. Nothing was changed.", name)
            case .gone:
                self.reloadRows(self.store.load())
            case .removed(let settings, _):
                self.generations[id, default: 0] += 1
                if self.editingID == id { self.cancelEditing() }
                self.reloadRows(settings)
            }
        }
    }

    /// Removes the server's token from the Keychain. The server stays listed.
    func forgetKey(_ id: String) {
        guard !isFixture else { return }
        let edits = edits
        write({ edits.forgetKey(id, in: $0) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .keychainFailed:
                self.formError = .keychainFailed
            case .gone, .removed:
                self.keyText = ""
                self.generations[id, default: 0] += 1
                self.reloadRows(self.store.load())
            }
        }
    }

    /// The list edits, shared with `voice-hub servers` (#103).
    private var edits: SpeechServerEdits { SpeechServerEdits(forgetCounts: forgetCounts) }

    // MARK: Saving (the list's one owner)

    /// Saves handed to the list's owner whose answer has not arrived yet.
    private(set) var savesInFlight = 0 { willSet { changed() } }
    var isSaving: Bool { savesInFlight > 0 }

    /// Hands `operation` to the list's one owner (`SpeechServerWriter`) and
    /// returns at once: the main thread never waits for it. `done` gets the
    /// answer on the main queue.
    private func write<T>(_ operation: @escaping (SpeechServerWriter.Transaction) -> T,
                          then done: @escaping (T) -> Void) {
        savesInFlight += 1
        SpeechServerWriter.owner(of: store).enqueue(keys: keyStore, operation) { [weak self] result in
            self?.savesInFlight -= 1
            done(result)
        }
    }

    // MARK: Probe

    private func check(_ id: String) {
        guard let row = row(id) else { return }
        generations[id, default: 0] += 1
        let ticket = generations[id]!
        let server = row.server
        let keyStore = keyStore
        let makeService = makeService
        let paths = paths
        setLight(.checking, for: id)
        work.async { [weak self] in
            let result = Self.probe(server, keyStore: keyStore, paths: paths, makeService: makeService)
            self?.deliver(result, id: id, ticket: ticket, checked: server)
        }
    }

    /// The path round Check runs (`probe`): the router's own on the Mac
    /// (`SpeechServerRouter.shared.paths`), so what Check binds, learns and
    /// finds is what speech uses next; elsewhere (tests) one over `store`.
    static func checkPaths(store: SpeechServerSettingsStore, keyStore: ServerKeyStore, dial: @escaping SpeechServerPaths.Dial,
                           environment: @escaping () -> SpeechServerPaths.Environment) -> SpeechServerPaths {
        SpeechServerPaths(isSelected: { store.load().location == .servers }, servers: { store.load().servers }, store: store,
                          loadKey: { try? keyStore.loadKey(server: $0) }, dial: dial, environment: environment)
    }

    /// One server's check (Check, and `voice-hub servers check`). Blocking:
    /// run it off the main thread. The token is read here and only handed to
    /// the client; without an address or a token the light is Not set up.
    ///
    /// - Bound: the router's path round (`SpeechServerPaths.check`).
    /// - Unbound (migrated, or added while its server was an older version):
    ///   first #85's check at its one saved address, where its speech goes
    ///   (an older server, a refused key and a server that is down end
    ///   here, as before). When that server is ready and its `/health` now
    ///   reports an `id` (#116: it was updated), the router's own binding
    ///   round follows, with the key the entry has: it binds only when the
    ///   authenticated `/server/info` confirms that `id`. Bound by it, the
    ///   entry is then checked as bound; otherwise #85's light stands.
    static func probe(_ server: SpeechServer, keyStore: ServerKeyStore, paths: SpeechServerPaths,
                      makeService: (ServerEndpoint, String) -> SpeechServerService) -> ServerProbe.Result {
        guard let endpoint = server.endpoint, let key = try? keyStore.loadKey(server: server.keyAccount) else {
            return ServerProbe.Result(light: .notSetUp)
        }
        guard server.serverID == nil else {
            // A bound server may have addresses it learned (Pair, a check): the key
            // goes only to the address that answers as this server, never to the
            // saved primary on trust.
            return probeBound(server, round: paths.check(server), key: key, makeService: makeService)
        }
        let legacy = ServerProbe.run(makeService(endpoint, key))
        guard case .ready = legacy.light, legacy.reportedID != nil else { return legacy }
        // Off main (`probe`'s callers): the binding round, then (once bound)
        // the bound entry's round over the addresses the server reported.
        let round = paths.check(server)
        guard case .ready = round.outcome, let saved = paths.saved(server.id), saved.serverID != nil,
              saved.keyItem == server.keyItem else { return legacy }
        return probeBound(saved, round: round, key: key, makeService: makeService)
    }

    /// The light of a bound entry from its path round: `/health` with no key
    /// at each address, the key went only to an address whose `id` is this
    /// server's, and the light comes from the Connect probes at the address
    /// that answered. Another device at a learned address never sees the
    /// key. The round's own writes (bind, learn, `last_path`) are the
    /// router's (`SpeechServerPaths`).
    private static func probeBound(_ server: SpeechServer, round: ServerRoundResult, key: String,
                                   makeService: (ServerEndpoint, String) -> SpeechServerService) -> ServerProbe.Result {
        switch round.outcome {
        case .ready(let via):
            guard let endpoint = ServerEndpoint(host: via.host, port: server.port) else {
                return ServerProbe.Result(light: .offline(.unreachable))
            }
            var result = ServerProbe.run(makeService(endpoint, key))
            // What `/server/info` said, with this key, about this key.
            result.keyName = round.verified?.keyName
            return result
        case .keyRefused(_, let reason):
            return ServerProbe.Result(light: .from(SpeechServerPaths.refusal(reason)))
        case .unreachable:
            return ServerProbe.Result(light: .from(SpeechServerPaths.failure(round.misses)))
        case .olderServer, .cancelled:
            return ServerProbe.Result(light: .offline(.unreachable))
        }
    }

    /// Called from the probe's queue; shows the light unless a newer probe,
    /// an edit or an engine switch came since. A newly reported server name
    /// is saved (it names the server until the user picks one), and so is
    /// the name the server gave for the key the check used, only while the
    /// entry still names that key's item (`checked`: the entry as the check
    /// read it; `SpeechServerEdits.saveChecked`).
    private func deliver(_ result: ServerProbe.Result, id: String, ticket: Int, checked: SpeechServer) {
        DispatchQueue.main.async { [self] in
            guard generations[id] == ticket, let current = row(id)?.server else { return }
            setLight(result.light, for: id)
            let reported = result.reportedName.flatMap { current.reportedName == $0 ? nil : $0 }
            let keyName = result.keyName.flatMap { current.keyName == $0 ? nil : $0 }
            if reported != nil || keyName != nil {
                let edits = edits
                write({ edits.saveChecked(reportedName: reported, keyName: keyName, of: checked, in: $0) }) { [weak self] settings in
                    if let settings { self?.reloadRows(settings) }
                }
            }
        }
    }

    private func setLight(_ light: ServerLight, for id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].light != light else { return }
        rows[index].light = light
    }

    /// Rows from `settings`. A row keeps its light while the servers are
    /// selected and it is still about the same saved server with the same
    /// key (same address and port, the same Keychain item, token still there
    /// or still missing); any other row goes back to resting, and a probe
    /// still running for it is dropped. A new key (`voice-hub servers`
    /// key change, Pair again, Edit → Key) is a new item (#106): a light or
    /// a probe of the replaced key never shows on the new one.
    private func reloadRows(_ settings: SpeechServerSettings) {
        let old = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let new = settings.servers.map { server -> Row in
            let hasKey = keyStore.hasKey(server: server.keyAccount)
            if location == .servers, let previous = old[server.id], previous.hasKey == hasKey,
               previous.server.endpoint == server.endpoint, previous.server.keyAccount == server.keyAccount {
                return Row(server: server, hasKey: hasKey, light: previous.light)
            }
            generations[server.id, default: 0] += 1
            return Row(server: server, hasKey: hasKey, light: Self.restingLight(server, hasKey: hasKey))
        }
        if new != rows { rows = new }
    }

    private func fillForm(name: String, host: String, port: Int) {
        nameText = name
        hostText = host
        portText = String(port)
        keyText = ""
        formError = nil
    }

    private static func restingLight(_ server: SpeechServer, hasKey: Bool) -> ServerLight {
        server.endpoint == nil || !hasKey ? .notSetUp : .notChecked
    }

    private func clearFormError() {
        if formError != nil { formError = nil }
    }

    private func changed() {
        #if canImport(Combine)
        objectWillChange.send()
        #endif
    }

    // MARK: RenderCheck

    #if DEBUG
    /// RenderCheck only: VOICEHUB_RENDER_SERVERS=ready|partial|offline|blocked|badkey|checking|notsetup|form
    /// shows two servers with the speech servers chosen, the first in that
    /// state (`form`: the add form with a refused address). Nothing is read
    /// from or written to the real settings or Keychain.
    func applyRenderFixture(_ value: String?) {
        guard let value, !value.isEmpty else { return }
        isFixture = true
        location = .servers
        let first = SpeechServer(id: "render-1", name: "Studio Linux", host: "100.64.0.7")
        let second = SpeechServer(id: "render-2", name: "", reportedName: "Laptop", host: "2001:db8::7", port: 18788)
        let light: ServerLight
        switch value {
        case "ready": light = .ready(ServerEngines(whisper: true, kokoro: true, piper: false))
        case "partial": light = .ready(ServerEngines(whisper: true, kokoro: false, piper: false))
        case "offline": light = .offline(.timeout)
        case "blocked": light = .offline(.blockedOnThisMac)
        case "badkey": light = .badKey(.invalid)
        case "checking": light = .checking
        case "notsetup": light = .notSetUp
        default: light = .notChecked
        }
        rows = [Row(server: first, hasKey: value != "notsetup", light: light),
                Row(server: second, hasKey: true, light: .ready(ServerEngines(whisper: true, kokoro: true, piper: true)))]
        if value == "form" {
            isEditing = true
            editingID = nil
            nameText = ""
            hostText = "studio.tail"
            portText = String(SpeechServer.defaultPort)
            formError = .invalidHost
        }
        applyPairingFixture(value)
    }

    /// RenderCheck only (#96): VOICEHUB_RENDER_SERVERS=pair-code|pair-key|pair-link|pair-link-bad|
    /// pair-wrong-code|pair-unfinished|found|found-none|lan-denied|detail.
    private func applyPairingFixture(_ value: String) {
        let serverID = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
        func newServer() {
            isEditing = true
            editingID = nil
            addMethod = .code
            hostText = "192.0.2.27"
            portText = String(SpeechServer.defaultPort)
        }
        switch value {
        case "pair-code":
            newServer()
        case "pair-key":
            newServer()
            addMethod = .key
        case "pair-wrong-code":
            newServer()
            pairMessage = L("Wrong code. %lld tries left.", 4)
        case "pair-unfinished":
            newServer()
            pairMessage = L("Pairing didn't finish: %@ may have made the key, but this Mac didn't get it. Nothing was added. On %@ run: voice-hub --yes pair %@",
                            "192.0.2.27", "192.0.2.27", thisMacName)
        case "pair-link":
            isEditing = true
            link = ServerPairingLink.parse("voicehub://pair?code=K7QM2XFD&id=\(serverID)&name=speech-box&platform=linux&port=8788&a=192" + ".168.1.27&a=100.64.0.5")
        case "pair-link-bad":
            isEditing = true
            linkUnusable = true
        case "found", "found-none", "lan-denied":
            newServer()
            hostText = ""
            browseState = value == "lan-denied" ? .denied : .ready
            lookedLongEnough = true
            if value == "found" {
                found = [FoundRow(server: FoundServer(serverID: serverID, name: "speech-box", platform: "linux", pairing: true,
                                                      host: "192.0.2.27", port: 8788), addedID: nil),
                         FoundRow(server: FoundServer(serverID: "0a0b0c0d-1e1f-4a2b-8c3d-4e5f6a7b8c9d", name: "Studio Linux",
                                                      platform: "macos", pairing: false, host: "192.0.2.28", port: 8788),
                                  addedID: "render-1")]
            }
        case "detail":
            if var first = rows.first {
                first.server.addresses = [ServerAddressRecord(host: "192.0.2.27", network: .lan, source: .server),
                                          ServerAddressRecord(host: "100.64.0.7", network: .tailscale, source: .server,
                                                              dnsName: "studio.example.ts.net"),
                                          ServerAddressRecord(host: "198.51.100.7", network: .lan, source: .typed)]
                first.server.serverID = serverID
                first.server.keyName = thisMacName
                rows[0] = first
                detailID = first.id
            }
        default:
            break
        }
    }
    #endif
}

#if canImport(Combine)
extension SpeechServersModel: ObservableObject {}
#endif

#if canImport(Security)
extension SpeechServersModel {
    /// The app's own model: UserDefaults, the login Keychain and the counters.
    convenience init() {
        self.init(store: SpeechServerSettingsStore(), keyStore: KeychainServerKeyStore.shared,
                  thisMacName: ThisMacPairingName.from(SCDynamicStoreCopyComputerName(nil, nil) as String?),
                  makeBrowser: { ServerBrowser() },
                  forgetCounts: { ServerFallbackLog.shared.forget(server: $0) },
                  environment: { ServerNetworkWatcher.currentEnvironment() },
                  paths: SpeechServerRouter.shared.paths)
        #if DEBUG
        applyRenderFixture(ProcessInfo.processInfo.environment["VOICEHUB_RENDER_SERVERS"])
        #endif
    }
}
#endif

// The typed token must never reach a log through `print`, `dump` or interpolation.
extension SpeechServersModel: CustomStringConvertible, CustomReflectable {
    var description: String { "SpeechServersModel(\(location.rawValue), \(rows.count) servers)" }
    var customMirror: Mirror {
        Mirror(self, children: ["location": location.rawValue, "servers": rows.map(\.server.displayName),
                                "lights": rows.map(\.light.titleKey)])
    }
}

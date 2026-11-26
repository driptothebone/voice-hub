import Foundation
#if canImport(Combine)
import Combine
#endif

// Speech servers (issues #55, #80): the popover's one "Speech: …" line, the
// origin label on Dashboard transcripts and the Dashboard's backup-use count. Foundation
// only, so it is tested on any platform. Unknown stays unknown: no line is
// shown until there is evidence (a check or a real request), and old
// transcripts without an origin get no label.

/// The popover's speech line. Shown only while the speech servers are the
/// chosen engine.
enum ServerSpeechLine: Equatable {
    /// This server answers, with speech to text and read-aloud on, and takes
    /// its key (the name it has in the list).
    case server(String)
    /// No server is doing (all of) the work; this Mac's models are.
    case thisMacBackup
    /// Neither: no server is doing it and no speech model is installed here.
    case offline

    /// "Speech: Studio Linux" (localized).
    var title: String {
        switch self {
        case .server(let name): return L("Speech: %@", name)
        case .thisMacBackup: return L("Speech: This Mac (backup)")
        case .offline: return L("Speech: Offline")
        }
    }

    /// - `selected`: the speech servers are the chosen engine.
    /// - `serverServing`: the latest evidence, from a check or a real request;
    ///   nil while there is none.
    /// - `servingName`: the server that did it, when `serverServing`.
    /// - `localAvailable`: a speech model is installed on this Mac.
    static func resolve(selected: Bool, serverServing: Bool?, servingName: String? = nil,
                        localAvailable: Bool) -> ServerSpeechLine? {
        guard selected, let serverServing else { return nil }
        if serverServing { return .server(servingName ?? L("Speech server")) }
        return localAvailable ? .thisMacBackup : .offline
    }
}

/// How often this Mac stood in for the speech servers over the last 7 days, from the
/// fallback log's list of recent fallbacks.
struct ServerBackupUse: Equatable {
    static let window: TimeInterval = 7 * 24 * 3600

    var count: Int
    /// The log keeps only the newest `ServerRoutingCounts.recentLimit` fallbacks
    /// and all of them are inside the window: the real count may be higher.
    var atLeast: Bool

    static let none = ServerBackupUse(count: 0, atLeast: false)

    static func lastWeek(_ counts: ServerRoutingCounts, now: Date) -> ServerBackupUse {
        let start = now.addingTimeInterval(-window)
        let inWindow = counts.recent.filter { $0.time > start }.count
        let full = counts.recent.count >= ServerRoutingCounts.recentLimit && inWindow == counts.recent.count
        return ServerBackupUse(count: inWindow, atLeast: full)
    }

    /// "3", or "100+" when the log may hold fewer than happened.
    var countText: String { atLeast ? "\(count)+" : "\(count)" }

    /// The Dashboard line (localized).
    var text: String { L("Backup (this Mac) used for speech in the last 7 days: %@", countText) }
}

/// Health check for the speech line: `GET /health` (open, it only proves the
/// server answers and says which engines are on), then `GET /voices`, which
/// needs a valid key with the `tts` scope (`503` comes after the key check,
/// so the key is good), then the `stt` scope (`checkTranscriptionAccess`).
/// Each request is bounded by the client's limits. Blocking: run it off main.
enum ServerSpeechCheck {
    static func canServe(_ service: SpeechServerService?) -> Bool {
        guard let service, let health = try? service.health(),
              health.whisper, health.kokoro || health.piper else { return false }
        do {
            _ = try service.voices(engine: nil)
        } catch SpeechServerError.unavailable {
            // Key accepted; read-aloud is busy. Health already says it is on.
        } catch {
            return false
        }
        return (try? service.checkTranscriptionAccess()) != nil
    }

    /// The display name of the first server in `servers` (in order) that can
    /// do the work now, or nil when none can. A server whose client cannot
    /// be made (no key) is passed over.
    static func firstServing(_ servers: [SpeechServer],
                             makeService: (SpeechServer) -> SpeechServerService?) -> String? {
        for server in servers where server.endpoint != nil {
            if canServe(makeService(server)) { return server.displayName }
        }
        return nil
    }
}

/// What the popover's speech line and the Dashboard's backup count show.
///
/// Call it from the main thread. The only network work is `check`, run on
/// `work` and bounded by the client's limits; nothing ever waits for it. The
/// latest evidence wins: a real request (from the fallback log's counts) or a
/// check that started after it. When a fallback and a server success both arrive
/// in one update their order is unknown, so neither is asserted: the line
/// goes back to unknown and a fresh check decides. A saved engine change
/// (from the settings store) is applied at once and drops a check still in
/// flight. A saved change of the server list (a server removed, renamed,
/// moved, re-addressed or given another token) does the same, even when the
/// engine choice stays on the servers. Change notifications are sent by hand (no
/// `@Published`) so the same code runs where Combine does not exist.
final class ServerSpeechStatusModel {
    private(set) var line: ServerSpeechLine? { willSet { changed() } }
    private(set) var backupUse: ServerBackupUse { willSet { changed() } }
    /// The Dashboard shows the count while the servers are chosen, or while the
    /// backup was used in the window.
    private(set) var showsBackupUse: Bool { willSet { changed() } }

    private let isSelected: () -> Bool
    private let check: () -> String?
    private let counts: () -> ServerRoutingCounts
    private let servers: () -> [SpeechServer]
    private let now: () -> Date
    private let work: DispatchQueue
    /// A popover reopened within this time reuses the last check.
    private let checkInterval: TimeInterval

    private var selected = false
    private var localAvailable = true
    private var serverServing: Bool?
    /// The server the latest evidence names, while `serverServing` is true.
    private var servingName: String?
    private var lastCounts: ServerRoutingCounts?
    /// The saved list the evidence was gathered against; nil until first read.
    private var lastServers: [SpeechServer]?
    private var lastCheck: Date?
    /// Bumped by every check and every new piece of evidence; a check that
    /// answers after newer evidence (or a change of engine) is dropped.
    private var generation = 0
    private var checking = false
    private var observers: [NSObjectProtocol] = []
    private let notifications: NotificationCenter?
    private let settingsNotifications: NotificationCenter?
    /// Set once a popover asked for a check; only then may an update that
    /// cannot tell the latest result start one by itself (the Dashboard
    /// alone never sends anything to a server).
    private var checkAllowed = false
    /// RenderCheck fixture: never checks, never reads the log.
    private var isFixture = false

    /// - `isSelected`: the speech servers are the chosen engine (a UserDefaults read).
    /// - `check`: blocking; the name of the first server that can do the
    ///   work now, or nil when none can.
    /// - `counts`: the fallback log's snapshot.
    /// - `servers`: the saved list (a UserDefaults read). A different list
    ///   (order, names, addresses, ids) drops the evidence and any check in
    ///   flight; a token change is announced by `.speechServersChanged`.
    /// - `notifications`: observe `.serverRoutingCountsChanged` there.
    /// - `settingsNotifications`: observe `.speechServersChanged` (posted by
    ///   `SpeechServerSettingsStore.save`) and UserDefaults' own change
    ///   notification there, so a saved engine change reaches the status
    ///   without anyone calling `refresh`.
    init(isSelected: @escaping () -> Bool,
         check: @escaping () -> String?,
         counts: @escaping () -> ServerRoutingCounts,
         servers: @escaping () -> [SpeechServer] = { [] },
         now: @escaping () -> Date = Date.init,
         checkInterval: TimeInterval = 30,
         work: DispatchQueue = DispatchQueue(label: "voicehub.server-speech-status", qos: .utility),
         notifications: NotificationCenter? = nil,
         settingsNotifications: NotificationCenter? = nil) {
        self.isSelected = isSelected
        self.check = check
        self.counts = counts
        self.servers = servers
        self.now = now
        self.checkInterval = checkInterval
        self.work = work
        self.notifications = notifications
        self.settingsNotifications = settingsNotifications
        line = nil
        backupUse = .none
        showsBackupUse = false
        if let notifications {
            observers.append(notifications.addObserver(forName: .serverRoutingCountsChanged, object: nil, queue: .main) { [weak self] _ in
                self?.countsChanged()
            })
        }
        if let settingsNotifications {
            // Every save of the list or a token (`.speechServersChanged`) drops
            // the evidence; a bare UserDefaults change only does when the
            // list differs.
            observers.append(settingsNotifications.addObserver(forName: .speechServersChanged, object: nil, queue: .main) { [weak self] _ in
                self?.countsChanged(settingsSaved: true)
            })
            observers.append(settingsNotifications.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.countsChanged()
            })
        }
    }

    deinit {
        for observer in observers {
            notifications?.removeObserver(observer)
            settingsNotifications?.removeObserver(observer)
        }
    }

    /// The popover opened (or the Dashboard appeared): re-read the engine
    /// choice and the counts, and check the servers when they are chosen and the
    /// last check is older than `checkInterval`.
    func refresh(localAvailable: Bool, checkServer: Bool = true) {
        guard !isFixture else { return }
        self.localAvailable = localAvailable
        if checkServer { checkAllowed = true }
        countsChanged()
        if checkServer, selected, !checking, lastCheck.map({ now().timeIntervalSince($0) >= checkInterval }) ?? true {
            startCheck()
        }
    }

    /// The fallback log or the saved engine choice changed: a request was
    /// done on a server or here, or the engine was switched.
    func countsChanged() { countsChanged(settingsSaved: false) }

    private func countsChanged(settingsSaved: Bool) {
        guard !isFixture else { return }
        syncSelection()
        let listChanged = syncServers(settingsSaved: settingsSaved)
        let new = counts()
        var orderUnknown = false
        if selected, let old = lastCounts {
            let fellBack = new.fallbacks > old.fallbacks
            let served = new.doneOnServer > old.doneOnServer
            if fellBack && served {
                // Both happened since the last look (notifications are
                // queued and the counters are cumulative): which one was
                // last cannot be told. Claim neither.
                orderUnknown = true
                forgetEvidence()
            } else if fellBack {
                evidence(nil)
            } else if served {
                evidence(new.lastServer?.name ?? L("Speech server"))
            }
        }
        lastCounts = new
        let use = ServerBackupUse.lastWeek(new, now: now())
        if use != backupUse { backupUse = use }
        let shows = selected || use.count > 0
        if shows != showsBackupUse { showsBackupUse = shows }
        update()
        if orderUnknown || listChanged, selected, checkAllowed, !checking { startCheck() }
    }

    // MARK: Private

    private func syncSelection() {
        let nowSelected = isSelected()
        guard nowSelected != selected else { return }
        selected = nowSelected
        // Evidence about the other engine choice says nothing about this one.
        serverServing = nil
        servingName = nil
        lastCheck = nil
        checking = false
        generation += 1
        // Requests counted around the switch are not evidence either: the
        // next look starts from the counts as they are now.
        lastCounts = nil
    }

    /// The saved servers (or a token) changed while the servers stay chosen:
    /// what was learned about the old list says nothing about the new one.
    /// Returns whether anything was dropped; a fresh check decides.
    private func syncServers(settingsSaved: Bool) -> Bool {
        let current = servers()
        let previous = lastServers
        lastServers = current
        guard settingsSaved || (previous != nil && previous != current) else { return false }
        guard selected else { return false } // an engine switch already reset it
        forgetEvidence()
        return true
    }

    /// The latest result is not known: show nothing, drop a check in flight
    /// (it may predate the requests) and let the next check run at once.
    private func forgetEvidence() {
        generation += 1
        checking = false
        serverServing = nil
        servingName = nil
        lastCheck = nil
    }

    /// `server`: the server that did it, or nil when this Mac did.
    private func evidence(_ server: String?) {
        generation += 1
        checking = false
        serverServing = server != nil
        servingName = server
    }

    private func startCheck() {
        generation += 1
        let ticket = generation
        checking = true
        lastCheck = now()
        let check = check
        work.async { [weak self] in
            self?.deliver(check(), ticket: ticket)
        }
    }

    /// Called from the check's queue; applies the answer on main unless newer
    /// evidence or an engine switch came since. The saved choice and the log
    /// are read again first, so a change that no notification announced yet
    /// still drops a late answer.
    private func deliver(_ serving: String?, ticket: Int) {
        DispatchQueue.main.async { [self] in
            countsChanged()
            guard generation == ticket else { return }
            checking = false
            serverServing = serving != nil
            servingName = serving
            update()
        }
    }

    private func update() {
        let new = ServerSpeechLine.resolve(selected: selected, serverServing: serverServing, servingName: servingName,
                                           localAvailable: localAvailable)
        if new != line { line = new }
    }

    private func changed() {
        #if canImport(Combine)
        objectWillChange.send()
        #endif
    }

    // MARK: RenderCheck

    #if DEBUG
    /// RenderCheck only: VOICEHUB_RENDER_SPEECH=server|backup|offline shows that
    /// line with the servers chosen, and a backup count of 3 on the Dashboard.
    /// Nothing is read from the real settings, Keychain or log.
    func applyRenderFixture(_ value: String?) {
        guard let value, !value.isEmpty else { return }
        isFixture = true
        generation += 1
        switch value {
        case "none": return
        case "server": line = .server("Studio Linux")
        case "offline": line = .offline
        default: line = .thisMacBackup
        }
        backupUse = ServerBackupUse(count: 3, atLeast: false)
        showsBackupUse = true
    }
    #endif
}

#if canImport(Combine)
extension ServerSpeechStatusModel: ObservableObject {}
#endif

#if canImport(Security)
extension ServerSpeechStatusModel {
    /// The app's model: the saved engine choice and list, the Keychain keys
    /// (read only off the main thread, inside the check) and the fallback log.
    static let shared: ServerSpeechStatusModel = {
        let model = ServerSpeechStatusModel(
            isSelected: { SpeechServerSettingsStore().load().location == .servers },
            check: {
                ServerSpeechCheck.firstServing(SpeechServerSettingsStore().load().servers) {
                    try? SpeechServerClient.configured(server: $0, keyStore: KeychainServerKeyStore.shared)
                }
            },
            counts: { ServerFallbackLog.shared.snapshot() },
            servers: { SpeechServerSettingsStore().load().servers },
            notifications: .default,
            settingsNotifications: .default)
        #if DEBUG
        model.applyRenderFixture(ProcessInfo.processInfo.environment["VOICEHUB_RENDER_SPEECH"])
        #endif
        return model
    }()
}
#endif

import Foundation

// Speech servers (issues #52, #80): send dictation, read-aloud and local-API
// speech to the servers in the list when they are selected, first one first,
// and give up on each fast so the next one, or this Mac's models, can do
// the work instead. Nothing here waits on a dead server:
//
// - connecting is bounded by `ServerTimeLimits.connect` (about 2 s);
// - a remote job is bounded by a budget from the audio length or text size,
//   after which the client stops waiting (the API has no cancel route);
// - after a server was unreachable or ran out of time, that server alone is
//   skipped for a short cool-down, so a queue of requests does not pay the
//   wait each time. The other servers are still asked.
//
// The router never runs local models itself: it answers `.done` (made on a
// server, which `server` on the value names), `.useThisMac` (do it locally)
// or `.cancelled`. Every request that was meant for the servers but goes
// local is counted in `ServerFallbackLog`, and so is every server that was
// asked and failed.

/// What asked for speech. Stable wire values for the fallback log.
enum ServerRequestSource: String, Codable, Equatable {
    case dictation
    case readAloud = "read_aloud"
    /// The local HTTP API (Hermes agents and other same-Mac clients).
    case api
}

enum ServerSpeechKind: String, Codable, Equatable {
    case stt, tts
}

/// The router's answer for one request.
enum ServerAttempt<Value> {
    /// Made on a server (the value says which).
    case done(Value)
    /// Do it with this Mac's models. `fallback` is nil when servers are not
    /// selected (nothing to count); otherwise it says why no server did it.
    case useThisMac(fallback: ServerFallbackEvent?)
    /// The caller cancelled; do not fall back.
    case cancelled
}

/// What a server made: the router records which server it was.
protocol ServerMadeValue {
    var server: SpeechServerRef? { get set }
}

extension ServerTranscript: ServerMadeValue {}
extension ServerSynthesizedAudio: ServerMadeValue {}

/// What the router knows about the servers right now, without contacting
/// them. Read by the UI to decide whether read-aloud can start with no local
/// model.
enum ServerRouteState: Equatable {
    /// This Mac is selected: no server is used.
    case notSelected
    /// Servers are selected and at least one is not known to be down:
    /// requests go to them first (if they all fail, this Mac's backup is used).
    case ready
    /// Servers are selected but every one is skipped, the first until
    /// `until`, because each was just unreachable or too slow (`reason`:
    /// `unreachable` or `timeout`, of the one that ends first).
    case coolingDown(reason: String, until: Date)
}

final class SpeechServerRouter {
    private let isSelected: () -> Bool
    private let servers: () -> [SpeechServer]
    private let makeClient: (SpeechServer) throws -> SpeechServerService
    private let log: ServerFallbackLog?
    private let budget: ServerRoutingBudget
    private let now: () -> Date
    private let diagnostics: (String) -> Void
    private let stateChanged: () -> Void
    /// The path rules (#80 PR 3) for bound entries. nil: every entry is
    /// routed to its one saved address, as in #85.
    let paths: SpeechServerPaths?

    private let lock = NSLock()
    /// Servers being skipped, by id.
    private var skips: [String: (until: Date, reason: String)] = [:]

    /// - `isSelected`: the user chose the speech servers (cheap: a UserDefaults read).
    /// - `servers`: the saved list in order; entries without a usable address
    ///   are left out.
    /// - `makeClient`: a client for one server and its saved key, or throws
    ///   `SpeechServerError.notConfigured`. Called once per server asked.
    /// - `stateChanged`: called (on the request's thread) when a cool-down
    ///   starts, so the UI can re-read `state()`. Its end is not announced:
    ///   `state()` reports when it ends.
    init(isSelected: @escaping () -> Bool,
         servers: @escaping () -> [SpeechServer],
         makeClient: @escaping (SpeechServer) throws -> SpeechServerService,
         log: ServerFallbackLog?,
         budget: ServerRoutingBudget = .standard,
         now: @escaping () -> Date = Date.init,
         diagnostics: @escaping (String) -> Void = { _ in },
         stateChanged: @escaping () -> Void = {},
         paths: SpeechServerPaths? = nil) {
        self.isSelected = isSelected
        self.servers = servers
        self.makeClient = makeClient
        self.log = log
        self.budget = budget
        self.now = now
        self.diagnostics = diagnostics
        self.stateChanged = stateChanged
        self.paths = paths
    }

    /// Whether requests go to the servers first. Says nothing about whether
    /// any is up; use it only to decide which local checks a request still needs.
    var routesToServer: Bool { isSelected() }

    /// Selected or not, and whether every server is being skipped after it
    /// was just unreachable or too slow. Cheap: no network request.
    func state() -> ServerRouteState {
        guard isSelected() else { return .notSelected }
        let ids = usable().map(\.id)
        // Nothing to skip: a request is counted as not_configured and done here.
        guard !ids.isEmpty else { return .ready }
        let current = now()
        lock.lock(); defer { lock.unlock() }
        var first: (until: Date, reason: String)?
        for id in ids {
            guard let skip = skips[id], current < skip.until else { return .ready }
            if let earlier = first, earlier.until <= skip.until { continue }
            first = skip
        }
        return first.map { .coolingDown(reason: $0.reason, until: $0.until) } ?? .ready
    }

    /// Transcribes a recording already saved on this Mac. The file is only
    /// read, never moved or deleted, so it is still there for the next
    /// server or a local retry. `localAvailable`: whether this Mac could do
    /// it (the model is installed); it is recorded with a fallback, it does
    /// not change the answer.
    func transcribe(audioFile: URL, model: String?, language: String?, source: ServerRequestSource,
                    localAvailable: Bool, isCancelled: (() -> Bool)? = nil) -> ServerAttempt<ServerTranscript> {
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: audioFile.path))?[.size] as? NSNumber)?.intValue ?? 0
        let limit = budget.transcription(audioBytes: bytes)
        return attempt(kind: .stt, source: source, localAvailable: localAvailable, isCancelled: isCancelled,
                       offered: { $0.speechToText }) { client in
            try client.transcribe(audioFile: audioFile, model: model, language: language,
                                  budget: limit, isCancelled: isCancelled)
        }
    }

    func synthesize(_ request: ServerSpeechRequest, source: ServerRequestSource, localAvailable: Bool,
                    isCancelled: (() -> Bool)? = nil) -> ServerAttempt<ServerSynthesizedAudio> {
        let limit = budget.synthesis(characters: request.text.count)
        return attempt(kind: .tts, source: source, localAvailable: localAvailable, isCancelled: isCancelled,
                       offered: { $0.readAloud(engine: request.engine) }) { client in
            try client.synthesize(request, budget: limit, isCancelled: isCancelled)
        }
    }

    private func usable() -> [SpeechServer] { servers().filter { $0.endpoint != nil } }

    /// The fallback reason when the only servers left said they offer no
    /// model of the kind asked (`/server/info`), so none was asked.
    static let noModelReason = "no_model"

    /// Asks each usable server in order, skipping those in cool-down, until
    /// one does the work. Each server gets the whole budget. A bound entry
    /// goes through its paths (`SpeechServerPaths.perform`); one whose last
    /// `/server/info` offered nothing of this kind (`offered` false) is
    /// skipped for it. An unbound entry, or one whose offers are not known,
    /// is asked exactly as in #85 and falls through on failure.
    private func attempt<Value: ServerMadeValue>(kind: ServerSpeechKind, source: ServerRequestSource,
                                                 localAvailable: Bool, isCancelled: (() -> Bool)?,
                                                 offered: (ServerInfoReport.Offers) -> Bool,
                                                 _ work: (SpeechServerService) throws -> Value) -> ServerAttempt<Value> {
        guard isSelected() else { return .useThisMac(fallback: nil) }
        if isCancelled?() == true { return .cancelled }
        let list = usable()
        guard !list.isEmpty else {
            return .useThisMac(fallback: fellBack(kind, source, reason: SpeechServerError.notConfigured.reason, tried: true,
                                                  last: nil, localAvailable, detail: "no server with an address"))
        }
        // The last failure (or, if no server was asked, the first skip) explains the fallback.
        var outcome: (reason: String, detail: String?, tried: Bool, server: SpeechServerRef)?
        for (index, server) in list.enumerated() {
            let ref = server.reference
            if let reason = coolingDownReason(server.id) {
                if outcome == nil { outcome = (reason, nil, false, ref) }
                continue
            }
            if isCancelled?() == true { return .cancelled }
            let routedByPaths = paths != nil && server.serverID != nil
            if routedByPaths, let offers = paths?.offers(for: server.id), !offered(offers) {
                // It said it has no model of this kind: not asked, not a failure.
                diagnostics("Speech server \(ref.name): \(kind.rawValue) skipped (it offers no model for it)")
                if outcome == nil { outcome = (Self.noModelReason, nil, false, ref) }
                continue
            }
            do {
                var value: Value
                if routedByPaths, let paths {
                    value = try paths.perform(server, offered: offered, isCancelled: isCancelled, work)
                } else {
                    // Unbound (or no path rules): its one saved address, as in #85.
                    paths?.usedUnbound(server)
                    value = try work(try makeClient(server))
                }
                value.server = ref
                log?.recordServer(ref, kind: kind)
                return .done(value)
            } catch SpeechServerError.cancelled {
                return .cancelled
            } catch is SpeechServerPaths.KindNotOffered {
                // This request's own round just learned it has no such model. Nothing was
                // sent, so it is a skip like the one above: no failure, no cool-down.
                diagnostics("Speech server \(ref.name): \(kind.rawValue) skipped (it offers no model for it)")
                if outcome == nil { outcome = (Self.noModelReason, nil, false, ref) }
                continue
            } catch {
                // A cancel that raced a network error is still a cancel.
                if isCancelled?() == true { return .cancelled }
                let failure = (error as? SpeechServerError) ?? .unreachable
                if failure == .unreachable || failure == .timeout { startCooldown(server.id, failure.reason) }
                log?.recordServerFailure(ref, reason: failure.reason)
                let more = list[(index + 1)...].contains { coolingDownReason($0.id) == nil }
                // Reason codes only: never the key, the audio, the text or remote text.
                diagnostics("Speech server \(ref.name): \(kind.rawValue) \(source.rawValue) failed (\(failure.description))\(more ? "; asking the next server" : "")")
                outcome = (failure.reason, failure.description, true, ref)
            }
        }
        // `list` is not empty, so every server either failed or was skipped.
        let last = outcome!
        return .useThisMac(fallback: fellBack(kind, source, reason: last.reason, tried: last.tried, last: last.server,
                                              localAvailable, detail: last.detail))
    }

    private func fellBack(_ kind: ServerSpeechKind, _ source: ServerRequestSource, reason: String, tried: Bool,
                          last: SpeechServerRef?, _ localAvailable: Bool, detail: String? = nil) -> ServerFallbackEvent {
        let event = ServerFallbackEvent(time: ServerFallbackEvent.timestamp(now()), direction: .serverToThisMac, kind: kind,
                                        source: source, reason: reason, serverTried: tried, localAvailable: localAvailable,
                                        server: last)
        log?.recordFallback(event)
        let how = tried ? (detail ?? reason)
            : reason == Self.noModelReason ? "\(reason), skipped" : "\(reason), skipped during cool-down"
        let local = localAvailable ? "" : "; no local model"
        diagnostics("Speech servers: \(kind.rawValue) \(source.rawValue) done on this Mac instead (\(how))\(local)")
        return event
    }

    private func coolingDownReason(_ id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let skip = skips[id] else { return nil }
        if now() < skip.until { return skip.reason }
        skips[id] = nil
        return nil
    }

    private func startCooldown(_ id: String, _ reason: String) {
        guard budget.cooldown > 0 else { return }
        lock.lock()
        skips[id] = (now().addingTimeInterval(budget.cooldown), reason)
        lock.unlock()
        stateChanged()
    }
}

#if canImport(Security)
extension SpeechServerRouter {
    /// The app's router: the saved list, each server's Keychain key, and the
    /// fallback log in Application Support. Bound entries go through the
    /// path rules (`SpeechServerPaths`), fed by `ServerNetworkWatcher`.
    static let shared = SpeechServerRouter(
        isSelected: { SpeechServerSettingsStore().load().location == .servers },
        servers: { SpeechServerSettingsStore().load().servers },
        makeClient: { try SpeechServerClient.configured(server: $0, keyStore: KeychainServerKeyStore.shared) },
        log: ServerFallbackLog.shared,
        diagnostics: { Diagnostics.log($0, to: Paths.diagnosticLog) },
        stateChanged: postRouteStateChanged,
        paths: SpeechServerPaths(
            isSelected: { SpeechServerSettingsStore().load().location == .servers },
            servers: { SpeechServerSettingsStore().load().servers },
            store: SpeechServerSettingsStore(),
            loadKey: { try? KeychainServerKeyStore.shared.loadKey(server: $0) },
            dial: SpeechServerPaths.clientDial,
            environment: { ServerNetworkWatcher.currentEnvironment() },
            diagnostics: { Diagnostics.log($0, to: Paths.diagnosticLog) },
            statusChanged: postRouteStateChanged))

    private static func postRouteStateChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .serverRouteStateChanged, object: nil) }
    }
}

extension Notification.Name {
    /// The shared router started a cool-down; re-read `SpeechServerRouter.shared.state()`.
    static let serverRouteStateChanged = Notification.Name("VoiceHub.serverRouteStateChanged")
}
#endif

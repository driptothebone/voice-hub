import Foundation

// Speech servers (issue #80 PR 3): the path half of `SpeechServerRouter`. It
// runs `ServerPathRules` against real servers and remembers, per entry, which
// path answers on which network. Foundation only; the Mac app feeds it
// network changes, wakes and a once-a-minute tick (`ServerNetworkWatcher`).
//
// - A **bound** entry's requests go to the path a round verified on this
//   network, else at once to the host that answered last here (`last_path`)
//   with a round next to it, else after a round. A connect that fails before
//   any byte is sent moves the request to the server's next path; only when
//   every path failed does the request fail (and the router's 30 s
//   cool-down start).
// - An **unbound** entry (migrated, older server, not verified yet) is routed
//   exactly as in #85 by the router itself, to its one saved address. Rounds
//   still run for it, so an upgraded server is bound through the binding
//   steps (`ServerPathRules.runRound`), with the saved key and the same
//   Keychain item. Until a round on this network ended on a final answer
//   about binding (`Memory.settledWith`), the minute tick runs one more,
//   at most once a minute (#116): it sends no key while `/health` names no
//   server (an older server, or nothing answered), so an update is noticed
//   without a wake or a network change, and a binding step that got no
//   answer or a commit that did not take is tried again. A settled entry
//   (key refused, `id` not confirmed, an older server's `/server/info`,
//   another entry's server) is not asked again on that network with that
//   key. A round that binds is followed by one round of the bound entry,
//   so the addresses the server reported are tried in order (Local
//   network first).
// - A network change or wake that arrives while a round runs is not lost:
//   it bumps `generation`, the running round's answer is then stale (its
//   dials may have started before the change) and is thrown away, and one
//   follow-up round runs (never two at once). Counters, status and origin
//   stay with the entry's `id`.
// - Every write a round makes (bind, learn, `last_path`) is one checked
//   write of the list's one owner (`SpeechServerWriter`), made on the list
//   as saved at that moment: saved together or not at all, and on failure
//   the previous list stays as it was. Nothing else is written here.

extension ServerRoundEntry {
    init(_ server: SpeechServer) {
        self.init(addresses: server.addresses, serverID: server.serverID)
    }
}

final class SpeechServerPaths {
    /// This Mac's network right now.
    struct Environment: Equatable {
        /// `ServerPathRules.fingerprint`; nil without an IPv4 network.
        var fingerprint: String?
        var hasTailscale: Bool
    }

    /// Makes one client for one address. `key` nil: a client that sends no
    /// key (for `/health`). Clients for requests report unsent failures.
    typealias Dial = (_ endpoint: ServerEndpoint, _ key: String?, _ limits: ServerTimeLimits) -> SpeechServerService

    /// What a request on a bound entry's paths came to, when it did not answer.
    private struct Memory {
        /// The entry as the rounds saw it; another saved entry starts over.
        var entry: ServerRoundEntry
        var port: Int
        /// The path the last round found, and the network it found it on.
        var verified: ServerPath?
        var verifiedOn: String?
        /// The network of the last finished full round (`nil` network included).
        var checkedOn: String??
        var status: ServerPathStatus = .notChecked
        var lastResult: ServerRoundResult?
        var offers: ServerInfoReport.Offers?
        var platform: String?
        var lastLANCheck: Date?
        /// Set when the last finished full round on `checkedOn` ended on a
        /// final answer about binding (#116, `bindRetryDue`): bound, the key
        /// refused, `/server/info` naming another `id` or saying it is an
        /// older server (`404`, unreadable), or the commit declined as
        /// another entry's server. It holds the key item (`keyItem`) the
        /// round used, so a new key is asked again. nil: not settled (no
        /// key sent, no answer to a key probe or `/server/info`, unreachable,
        /// or a commit that did not take). A stale or cancelled round
        /// leaves it as it was.
        var settledWith: String?? = nil
        /// When the minute tick last asked an unbound entry again.
        var lastBindRetry: Date?
        /// A round in flight: others wait for it instead of starting one.
        var running: DispatchGroup?
        /// The binding a round could not save (`sameServer`, a failed commit).
        var bindingProblem: ServerBindingError?

        init(_ server: SpeechServer) {
            entry = ServerRoundEntry(server)
            port = server.port
        }
    }

    private let isSelected: () -> Bool
    private let servers: () -> [SpeechServer]
    private let store: SpeechServerSettingsStore?
    private let loadKey: (String) -> String?
    private let dial: Dial
    private let environment: () -> Environment
    private let now: () -> Date
    private let rounds: DispatchQueue
    private let diagnostics: (String) -> Void
    private let statusChanged: () -> Void
    private let requestWait: TimeInterval

    private let lock = NSLock()
    private var memory: [String: Memory] = [:]
    /// Bumped by every `networkChanged` (network change or wake). A round
    /// notes it when it starts; a round that finishes under another number
    /// started before the change and its answer is not trusted.
    private var generation = 0

    /// The server said (`/server/info`) it has no model of the kind a request
    /// needs: thrown by `perform` before anything is sent. Not a failure, so
    /// it never starts a cool-down.
    struct KindNotOffered: Error {}

    /// - `store`: where a round's bind/learn/`last_path` is committed; nil
    ///   never writes.
    /// - `loadKey`: the key in the entry's own item (`SpeechServer.keyAccount`), read off the main thread.
    /// - `statusChanged`: a round changed an entry's status (any thread).
    init(isSelected: @escaping () -> Bool,
         servers: @escaping () -> [SpeechServer],
         store: SpeechServerSettingsStore?,
         loadKey: @escaping (String) -> String?,
         dial: @escaping Dial,
         environment: @escaping () -> Environment,
         now: @escaping () -> Date = Date.init,
         rounds: DispatchQueue = DispatchQueue(label: "voicehub.speech-server-paths", qos: .utility,
                                               attributes: .concurrent),
         diagnostics: @escaping (String) -> Void = { _ in },
         statusChanged: @escaping () -> Void = {},
         requestWait: TimeInterval = SpeechServerPaths.longestRound) {
        self.requestWait = requestWait
        self.isSelected = isSelected
        self.servers = servers
        self.store = store
        self.loadKey = loadKey
        self.dial = dial
        self.environment = environment
        self.now = now
        self.rounds = rounds
        self.diagnostics = diagnostics
        self.statusChanged = statusChanged
    }

    /// The app's dial: a `SpeechServerClient` per address; request clients
    /// report connect failures so the request can try the next path.
    static func clientDial(_ endpoint: ServerEndpoint, _ key: String?, _ limits: ServerTimeLimits) -> SpeechServerService {
        let client = key.map { SpeechServerClient(endpoint: endpoint, key: $0, limits: limits) }
            ?? SpeechServerClient(healthOnly: endpoint, limits: limits)
        client.reportsUnsentFailures = true
        return client
    }

    // MARK: What the router and Settings read

    func status(for id: String) -> ServerPathStatus {
        lock.lock(); defer { lock.unlock() }
        return memory[id]?.status ?? .notChecked
    }

    /// The `/health` round trip, in milliseconds, of the path in use (design
    /// §4 A1: "Local network · 4 ms"); nil before a round answered there.
    func latency(for id: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        switch memory[id]?.status {
        case .ready(let via, _)?, .olderServer(let via)?: return healthTimes[id]?[via]
        default: return nil
        }
    }

    /// The last `/health` round trip per path that answered, by entry id.
    private var healthTimes: [String: [ServerPath: Int]] = [:]

    private func recordHealthTime(_ id: String, _ path: ServerPath, milliseconds: Int) {
        lock.lock(); healthTimes[id, default: [:]][path] = milliseconds; lock.unlock()
    }

    /// What the server's last `/server/info` said it offers; nil = not known
    /// (the server is then asked, as in #85).
    func offers(for id: String) -> ServerInfoReport.Offers? {
        lock.lock(); defer { lock.unlock() }
        return memory[id]?.offers
    }

    /// The binding the last round could not save, if any.
    func bindingProblem(for id: String) -> ServerBindingError? {
        lock.lock(); defer { lock.unlock() }
        return memory[id]?.bindingProblem
    }

    /// The grey note of a server that answers on a less preferred path.
    func note(for id: String) -> String? { ServerPathRules.fallbackNote(status(for: id)) }

    /// Some round is running now (diagnostics and tests).
    var isRoundRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return memory.values.contains { $0.running != nil }
    }

    // MARK: Requests

    /// Runs `work` on a bound entry's server: on the path in use, else the
    /// remembered one, else the one a round finds; a connect that fails
    /// before any byte was sent moves on to the next path. Throws the
    /// failure when no path could take it: `unreachable` (or the closed
    /// network / ATS block every path gave) when every path failed, the
    /// refusal when the key was refused, `notConfigured` without a key.
    /// `offered`: whether the server's `/server/info` offers a model of the
    /// request's kind. It is asked again just before the request is sent, so
    /// what this request's own round just learned counts (`KindNotOffered`);
    /// an entry whose offers are not known is asked.
    func perform<Value>(_ server: SpeechServer, offered: (ServerInfoReport.Offers) -> Bool = { _ in true },
                        isCancelled: (() -> Bool)?,
                        _ work: (SpeechServerService) throws -> Value) throws -> Value {
        guard server.serverID != nil, !server.isDamaged else { throw SpeechServerError.notConfigured }
        guard let key = loadKey(server.keyAccount) else { throw SpeechServerError.notConfigured }
        var excluded = Set<String>()
        var lastFailure: SpeechServerError = .unreachable
        while true {
            if isCancelled?() == true { throw SpeechServerError.cancelled }
            let env = environment()
            let path: ServerPath
            switch excluded.isEmpty ? plan(server, env) : .round {
            case .use(let verified):
                path = verified
            case .remembered(let remembered):
                path = remembered
                startRound(server)
            case .round:
                let result = roundNow(server, key: key, excluding: excluded, isCancelled: isCancelled)
                switch result.outcome {
                case .ready(let via): path = via
                case .cancelled: throw SpeechServerError.cancelled
                case .keyRefused(_, let reason): throw Self.refusal(reason)
                case .olderServer, .unreachable:
                    throw excluded.isEmpty ? Self.failure(result.misses) : lastFailure
                }
            }
            // After the round above: what it just learned about this kind counts.
            if let known = offers(for: server.id), !offered(known) { throw KindNotOffered() }
            guard let endpoint = ServerEndpoint(host: path.host, port: server.port) else { throw SpeechServerError.notConfigured }
            do {
                let value = try work(dial(endpoint, key, Self.requestLimits(path)))
                afterRequest(server, on: path, env: env)
                return value
            } catch let unsent as ServerRequestNotSent {
                // Nothing reached the server: its next path takes the request.
                diagnostics("Speech server \(server.displayName): \(path.step.labelKey) path did not connect (\(unsent.error.reason)); trying its next path")
                lastFailure = unsent.error
                excluded.insert(path.host)
                forgetVerified(server.id, path)
            } catch let error as SpeechServerError {
                // After the audio or text was sent: as in #85, the next server
                // (or this Mac) takes it, and the next request checks again.
                if error == .unreachable || error == .timeout { forgetVerified(server.id, path) }
                throw error
            }
        }
    }

    /// An unbound entry was just used (routed as in #85): if no round ran
    /// for it on this network yet, run one next to it, so an upgraded server
    /// is noticed and bound.
    func usedUnbound(_ server: SpeechServer) {
        let env = environment()
        let due: Bool = {
            lock.lock(); defer { lock.unlock() }
            let state = current(server)
            return state.checkedOn != .some(env.fingerprint) && state.running == nil
        }()
        if due { startRound(server) }
    }

    // MARK: Rounds the app starts

    /// The network changed (`NWPathMonitor`, debounced) or the Mac woke: the
    /// path in use is no longer trusted, and every server gets a new round
    /// (at most one per server at a time). Counters, status and origin stay
    /// with the entry's `id`. A server whose round is running now gets its
    /// new round when that one finishes (its answer is stale).
    func networkChanged() {
        lock.lock()
        generation += 1
        for id in memory.keys {
            memory[id]?.verified = nil
            memory[id]?.verifiedOn = nil
            // Checked on no network until a round that started after this one.
            memory[id]?.checkedOn = nil
        }
        lock.unlock()
        guard isSelected() else { return }
        for server in servers() where Self.isRoutable(server) { startRound(server) }
    }

    /// The once-a-minute tick: a LAN check for servers in use over Tailscale
    /// or a typed address whose LAN check is due (every minute), and a
    /// round for any server not checked on this network yet, and (#116) one
    /// more round, at most once a minute, for an unbound entry whose last
    /// round here did not settle its binding (`bindRetryDue`).
    func maintenance() {
        guard isSelected() else { return }
        let env = environment()
        for server in servers() where Self.isRoutable(server) {
            lock.lock()
            let state = current(server)
            let inUse = state.verifiedOn == env.fingerprint ? state.verified : nil
            let lanDue = server.serverID != nil && state.running == nil
                && ServerPathRules.lanRetryDue(state.entry, inUse: inUse, lastLANCheck: state.lastLANCheck, now: now())
            let roundDue = state.running == nil && state.checkedOn != .some(env.fingerprint)
            let bindDue = !roundDue && Self.bindRetryDue(server, state, fingerprint: env.fingerprint, now: now())
            if lanDue { memory[server.id]?.lastLANCheck = now() }
            if bindDue { memory[server.id]?.lastBindRetry = now() }
            lock.unlock()
            if roundDue || bindDue { startRound(server) } else if lanDue { startLANCheck(server) }
        }
    }

    /// An unbound entry already checked on this network gets one more round
    /// at most once a minute while that check did not settle its binding
    /// (`Memory.settledWith`): its `/health` named no server (an older
    /// server, or no answer), a key probe or `/server/info` got no answer
    /// (a timeout, a dropped connection, a `5xx`), or the binding it confirmed could
    /// not be saved. Such a round sends no key while `/health` reports no
    /// `id`; then it is the binding round (key probes, authenticated
    /// `/server/info`, bound only when that confirms the same `id`). A
    /// settled entry (key refused, `id` not confirmed, an older server's
    /// `/server/info`, another entry's server) is not asked again on this
    /// network with that key: the next network change, wake, Check or new
    /// key asks again.
    private static func bindRetryDue(_ server: SpeechServer, _ state: Memory, fingerprint: String?, now: Date) -> Bool {
        guard server.serverID == nil, state.running == nil, state.checkedOn == .some(fingerprint),
              state.settledWith != .some(server.keyItem) else { return false }
        guard let last = state.lastBindRetry else { return true }
        return now.timeIntervalSince(last) >= ServerPathRules.lanRetryInterval - ServerPathRules.lanRetrySlack
    }

    /// One round now for one entry, waiting for it: Settings' Check and
    /// `voice-hub servers check` (#116: bound or not, the router's own round,
    /// which binds an unbound entry when `/server/info` confirms its
    /// `/health` `id`). A round that just bound the entry is followed by one
    /// round of the bound entry, whose answer is returned: the addresses the
    /// server reported are then tried in order, Local network first.
    @discardableResult
    func check(_ server: SpeechServer) -> ServerRoundResult {
        let result = roundNow(server, key: loadKey(server.keyAccount), excluding: [], isCancelled: nil, reuse: false)
        guard let bound = boundNow(server, after: result) else { return result }
        return roundNow(bound, key: loadKey(bound.keyAccount), excluding: [], isCancelled: nil, reuse: false)
    }

    /// The saved entry, when `server` was unbound, `result` confirmed its
    /// server and the list now holds it bound with the same key item (this
    /// round's commit, or another round's): nil otherwise.
    private func boundNow(_ server: SpeechServer, after result: ServerRoundResult) -> SpeechServer? {
        guard server.serverID == nil, case .ready = result.outcome, result.verified != nil,
              let now = saved(server.id),
              now.serverID != nil, now.keyItem == server.keyItem, Self.isRoutable(now) else { return nil }
        return now
    }

    /// The entry as saved now (`servers`), by id.
    func saved(_ id: String) -> SpeechServer? { servers().first { $0.id == id } }

    /// Forget a removed entry.
    func forget(_ id: String) {
        lock.lock(); memory[id] = nil; healthTimes[id] = nil; lock.unlock()
    }

    // MARK: Private

    private static func isRoutable(_ server: SpeechServer) -> Bool {
        !server.isDamaged && server.endpoint != nil
    }

    /// The entry's memory, started over when the saved entry is no longer
    /// the one it was about. Call with the lock held.
    private func current(_ server: SpeechServer) -> Memory {
        if let state = memory[server.id], state.entry == ServerRoundEntry(server), state.port == server.port { return state }
        let fresh = Memory(server)
        memory[server.id] = fresh
        return fresh
    }

    private func plan(_ server: SpeechServer, _ env: Environment) -> ServerPathRules.RequestPlan {
        lock.lock(); defer { lock.unlock() }
        let state = current(server)
        return ServerPathRules.requestPlan(state.entry, fingerprint: env.fingerprint, thisMacHasTailscale: env.hasTailscale,
                                           verified: state.verified, verifiedOn: state.verifiedOn,
                                           lastPath: server.lastPath)
    }

    private func forgetVerified(_ id: String, _ path: ServerPath) {
        lock.lock(); defer { lock.unlock() }
        if memory[id]?.verified == path { memory[id]?.verified = nil }
    }

    private func afterRequest(_ server: SpeechServer, on path: ServerPath, env: Environment) {
        guard path.step != .localNetwork else { return }
        lock.lock()
        let state = current(server)
        let due = state.running == nil
            && ServerPathRules.lanRetryDue(state.entry, inUse: path, lastLANCheck: state.lastLANCheck, now: now())
        if due { memory[server.id]?.lastLANCheck = now() }
        lock.unlock()
        if due { startLANCheck(server) }
    }

    /// A round next to whatever runs now, unless one is already running.
    private func startRound(_ server: SpeechServer) {
        guard let group = claimRound(server) else { return }
        let key = loadKeyOffMain(server.keyAccount)
        rounds.async { [self] in
            let (generation, env) = snapshot()
            let run = runRound(server, key: key(), env: env, excluding: [], onlySteps: nil, isCancelled: nil)
            let stale = finish(server, run, env: env, generation: generation, group: group)
            // #116: it just bound the entry at the one address it had; the
            // addresses the server reported get a round (Local network first).
            // Once: the follow-up is a bound entry's round, which never binds.
            if !stale, let bound = boundNow(server, after: run.result) { startRound(bound) }
        }
    }

    private func startLANCheck(_ server: SpeechServer) {
        guard let group = claimRound(server) else { return }
        let key = loadKeyOffMain(server.keyAccount)
        rounds.async { [self] in
            let (generation, env) = snapshot()
            let run = runRound(server, key: key(), env: env, excluding: [], onlySteps: [.localNetwork],
                               isCancelled: nil)
            finish(server, run, env: env, generation: generation, group: group, lanCheck: true)
        }
    }

    /// The invalidation number and this Mac's network, read together just
    /// before a round's first dial: the number first, so a change between the
    /// two reads makes the round stale (and one follow-up) rather than trusted.
    private func snapshot() -> (generation: Int, env: Environment) {
        lock.lock()
        let number = generation
        lock.unlock()
        return (number, environment())
    }

    /// The key is read on the round's queue, never by the caller.
    private func loadKeyOffMain(_ id: String) -> () -> String? {
        let loadKey = loadKey
        return { loadKey(id) }
    }

    /// Marks a round as running, or nil when one already is.
    private func claimRound(_ server: SpeechServer) -> DispatchGroup? {
        lock.lock(); defer { lock.unlock() }
        guard current(server).running == nil else { return nil }
        let group = DispatchGroup()
        group.enter()
        memory[server.id]?.running = group
        return group
    }

    /// A round for a request: waits for one already running (at most one per
    /// server) and reuses its answer, or runs its own. Only an answer from a
    /// round that started after the last network change or wake is returned:
    /// when the request's own round turns out stale, the request takes the
    /// follow-up round's answer (or runs the next round itself), at most
    /// `staleRetries` times, so a flapping network cannot hold it forever.
    /// A stale round of its own that cannot be retried any more (budget used
    /// up, or the one whole-call deadline passed) gives `unreachable`, never
    /// its own stale answer.
    private func roundNow(_ server: SpeechServer, key: String?, excluding: Set<String>,
                          isCancelled: (() -> Bool)?, reuse: Bool = true) -> ServerRoundResult {
        var staleRounds = 0
        // One bound on the whole wait, however many rounds go stale meanwhile.
        let deadline = DispatchTime.now() + requestWait
        while true {
            if isCancelled?() == true { return ServerRoundResult(outcome: .cancelled, misses: []) }
            lock.lock()
            let running = current(server).running
            lock.unlock()
            if let running {
                if DispatchTime.now() >= deadline {
                    diagnostics("Speech server \(server.displayName): no check finished on a steady network within \(Int(requestWait)) s")
                    return ServerRoundResult(outcome: .unreachable, misses: [])
                }
                _ = running.wait(timeout: deadline)
                let fingerprint = environment().fingerprint
                lock.lock()
                let state = current(server)
                lock.unlock()
                // A stale round left no `checkedOn`: it is never reused. After
                // this request's own round went stale, the round it waited for
                // started after the change, so even Settings' Test takes it.
                if reuse || staleRounds > 0, excluding.isEmpty, state.checkedOn == .some(fingerprint),
                   let result = state.lastResult {
                    return result
                }
                if state.running === running || DispatchTime.now() >= deadline {
                    diagnostics("Speech server \(server.displayName): no check finished on a steady network within \(Int(requestWait)) s")
                    return ServerRoundResult(outcome: .unreachable, misses: [])
                }
                continue
            }
            guard let group = claimRound(server) else { continue }
            let (generation, env) = snapshot()
            let run = runRound(server, key: key, env: env, excluding: excluding, onlySteps: nil, isCancelled: isCancelled)
            let result = run.result
            let stale = finish(server, run, env: env, generation: generation, group: group, partial: !excluding.isEmpty)
            // Its dials may have started before the change: the answer is not
            // this network's, and the follow-up `finish` started answers instead.
            if stale, staleRounds < Self.staleRetries, DispatchTime.now() < deadline {
                staleRounds += 1
                continue
            }
            if stale {
                // No retry left (budget used up or the one deadline passed):
                // the stale answer (ready, key refused) is not this network's
                // either, so it is never returned. A cancelled one stays a
                // cancel, which is neither a result nor a failure.
                if result.outcome == .cancelled || isCancelled?() == true {
                    return ServerRoundResult(outcome: .cancelled, misses: [])
                }
                diagnostics("Speech server \(server.displayName): the network kept changing during \(staleRounds + 1) checks; none of them is used")
                return ServerRoundResult(outcome: .unreachable, misses: [])
            }
            return result
        }
    }

    /// How many stale rounds of its own a request lets the next round replace.
    private static let staleRetries = 3

    /// How long a request or Settings' Test waits for rounds in all, stale
    /// ones included (`requestWait`): a generous bound on one round, every
    /// step's dial plus the key probes.
    static let longestRound: TimeInterval = 30

    /// The limits of one dial on `path`: its step's connect timeout.
    static func dialLimits(_ path: ServerPath) -> ServerTimeLimits {
        ServerTimeLimits(connect: path.step.timeout, quickRequest: path.step.timeout + 2,
                         pollInterval: ServerTimeLimits.standard.pollInterval)
    }

    /// A request's limits on `path`: #85's limits, with Tailscale's longer
    /// connect timeout on the Tailscale and typed steps.
    static func requestLimits(_ path: ServerPath) -> ServerTimeLimits {
        var limits = ServerTimeLimits.standard
        limits.connect = max(limits.connect, path.step.timeout)
        return limits
    }

    /// One round's answer, and whether a step that carries the key got a
    /// final answer about binding (#116): a key probe refused the key, or
    /// `/server/info` answered at all (a report, confirming or naming
    /// another `id`; `404` or unreadable; a refusal). A key probe or
    /// `/server/info` with no answer (a timeout, a dropped connection, a
    /// `5xx`: `ServerInfoAnswer.failed`), and
    /// a round that sent no key, did not. Whether a confirmed binding was
    /// saved is `finish`'s (`settles`).
    private struct RoundRun {
        let result: ServerRoundResult
        let finalAnswer: Bool
    }

    private func runRound(_ server: SpeechServer, key: String?, env: Environment, excluding: Set<String>,
                          onlySteps: Set<ServerPathStep>?, isCancelled: (() -> Bool)?) -> RoundRun {
        let port = server.port
        let dial = dial
        let id = server.id
        let answered = Flag()
        func endpoint(_ path: ServerPath) -> ServerEndpoint? { ServerEndpoint(host: path.host, port: port) }
        let io = ServerRoundIO(
            health: { [weak self] paths in
                let answers = AnswerBox()
                let group = DispatchGroup()
                for path in paths {
                    guard let endpoint = endpoint(path) else { continue }
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let started = DispatchTime.now().uptimeNanoseconds
                        let answer = Self.healthAnswer(dial(endpoint, nil, Self.dialLimits(path)))
                        if case .answered = answer {
                            let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                            self?.recordHealthTime(id, path, milliseconds: Int(elapsed))
                        }
                        answers.set(path, answer)
                        group.leave()
                    }
                }
                let longest = paths.map(\.step.timeout).max() ?? 1
                _ = group.wait(timeout: .now() + longest + 3)
                return answers.all
            },
            checkKey: { path in
                guard let key else { return .refused(authReason: "missing_key") } // nothing is sent
                guard let endpoint = endpoint(path) else { return .failed(.unreachable) }
                let answer = Self.keyCheck(dial(endpoint, key, Self.dialLimits(path)))
                // The server refused this key: final. No answer is not.
                if case .refused = answer { answered.mark() }
                return answer
            },
            serverInfo: { path in
                guard let key, let endpoint = endpoint(path) else { return .failed }
                let answer = Self.infoAnswer(dial(endpoint, key, Self.dialLimits(path)))
                // The server said who it is, that it is older, or refused: final.
                if answer != .failed { answered.mark() }
                return answer
            },
            isCancelled: { isCancelled?() == true })
        let result = ServerPathRules.runRound(ServerRoundEntry(server), thisMacHasTailscale: env.hasTailscale, io: io,
                                              excluding: excluding, onlySteps: onlySteps)
        return RoundRun(result: result, finalAnswer: answered.isMarked)
    }

    /// Records a round: the status and path in memory, and what it proved
    /// in one commit (bind, learn, `last_path`). A refused or failed write
    /// changes nothing saved; the memory then stays unbound. A round that
    /// started before the last network change or wake (`generation`) is
    /// stale: it saves and remembers no path, status or network (what it
    /// learned about the server itself, its offers and platform, stays), and
    /// one follow-up round takes its place. Returns whether it was stale.
    @discardableResult
    private func finish(_ server: SpeechServer, _ run: RoundRun, env: Environment, generation startedAt: Int,
                        group: DispatchGroup, lanCheck: Bool = false, partial: Bool = false) -> Bool {
        let result = run.result
        var committed: SpeechServer?
        var problem: ServerBindingError?
        lock.lock()
        let staleBeforeSaving = generation != startedAt
        lock.unlock()
        if !staleBeforeSaving, case .ready(let via) = result.outcome {
            (committed, problem) = save(server, result, via: via, fingerprint: env.fingerprint)
        }
        lock.lock()
        var state = current(server)
        let before = state.status
        if let committed {
            // The saved entry moved on (bound, learned): so does the memory.
            state.entry = ServerRoundEntry(committed)
            state.port = committed.port
        }
        // Checked again here: a change may have come while the commit ran.
        let stale = generation != startedAt
        if !stale {
            if lanCheck {
                state.status = ServerPathRules.status(afterLANCheck: result, previous: state.status)
                if case .ready(let via) = result.outcome {
                    state.verified = via
                    state.verifiedOn = env.fingerprint
                }
            } else if result.outcome != .cancelled {
                state.status = ServerPathRules.status(after: result, bound: (committed ?? server).serverID != nil,
                                                      previous: state.status)
                switch result.outcome {
                case .ready(let via) where (committed ?? server).serverID != nil:
                    state.verified = via
                    state.verifiedOn = env.fingerprint
                case .ready, .olderServer:
                    break
                default:
                    state.verified = nil
                }
                if !partial {
                    state.checkedOn = .some(env.fingerprint)
                    state.lastResult = result
                    state.settledWith = Self.settles(server, run, committed: committed, problem: problem)
                        ? .some(server.keyItem) : nil
                }
            }
            if case .ready = result.outcome { state.bindingProblem = problem }
        }
        if let offers = result.offers { state.offers = offers }
        if let platform = result.platform { state.platform = platform }
        state.running = nil
        memory[server.id] = state
        let changed = state.status != before
        lock.unlock()
        group.leave()
        if changed { statusChanged() }
        if stale { followUpRound(server.id) }
        return stale
    }

    /// Whether a finished round settled an unbound entry's binding on this
    /// network (#116, `Memory.settledWith`). A round that confirmed the
    /// server settles it only when the binding was saved, or was declined
    /// because another entry is bound to that server (`sameServer`); a
    /// commit that did not take (a refused or failed write, the entry
    /// changed meanwhile) leaves it open for the next minute. Otherwise
    /// the round's own final answer decides (`RoundRun.finalAnswer`).
    private static func settles(_ server: SpeechServer, _ run: RoundRun, committed: SpeechServer?,
                                problem: ServerBindingError?) -> Bool {
        guard server.serverID == nil, case .ready = run.result.outcome, run.result.verified != nil else {
            return run.finalAnswer
        }
        if committed?.serverID != nil { return true }
        if case .sameServer? = problem { return true }
        return false
    }

    /// The one round that takes a stale round's place, for the entry as saved
    /// now, if it is still routable. A request's round may have started first;
    /// it began after the change too, so nothing is lost.
    private func followUpRound(_ id: String) {
        guard isSelected(), let server = servers().first(where: { $0.id == id }), Self.isRoutable(server) else { return }
        startRound(server)
    }

    /// The one write of a round that answered: an unbound entry is bound
    /// (with the reported addresses and key name), a bound one learns, and
    /// the network's `last_path` is remembered. Applied to the list as saved
    /// now, and only while the entry is still the one the round was about.
    /// Returns the saved entry when a commit took, else the problem.
    private func save(_ server: SpeechServer, _ result: ServerRoundResult, via: ServerPath,
                      fingerprint: String?) -> (SpeechServer?, ServerBindingError?) {
        guard let store else { return (nil, nil) }
        // One write of the list's one owner (`SpeechServerWriter`), on the
        // list as saved now: a key switched meanwhile is never undone.
        var problem: ServerBindingError?
        var wasBound = false
        // Off main: a round runs on `rounds` or on the thread of a request
        // that dials the server (a job or HTTP worker, never the main thread).
        let outcome = SpeechServerWriter.owner(of: store).perform(keys: nil) { tx in
            tx.update { settings in
                // The round's key is the one in `server`'s item: once the entry
                // names another item, what the round proved (the key's name
                // above all) is about a key no longer used, and is not saved.
                guard let saved = settings.server(id: server.id), ServerRoundEntry(saved) == ServerRoundEntry(server),
                      saved.port == server.port, saved.keyItem == server.keyItem, !saved.isDamaged else { return false }
                wasBound = saved.serverID != nil
                let before = settings
                do {
                    if let verified = result.verified {
                        if saved.serverID == nil { try settings.bind(server.id, verified) } else { try settings.learn(server.id, verified) }
                    }
                    // An unbound entry stays exactly as #85 wrote it: no path is saved for it.
                    if settings.server(id: server.id)?.serverID != nil, let fingerprint {
                        // A host the learn just dropped is not remembered; the rest still saves.
                        _ = try? settings.recordPath(server.id, fingerprint: fingerprint, host: via.host)
                    }
                } catch let error as ServerBindingError {
                    problem = error
                    return false
                } catch {
                    return false
                }
                // Nothing new: nothing is written, nothing is reported.
                return settings != before
            }
        }
        switch outcome {
        case .saved(let settings):
            return (settings.server(id: server.id), nil)
        case .declined:
            if case .sameServer(let other)? = problem {
                diagnostics("Speech server \(server.displayName): the same server as another entry (\(other)); nothing bound")
            }
            return (nil, problem)
        case .notSaved, .cancelled:
            // `commit` put the previous list back: nothing of this round is saved.
            diagnostics("Speech server \(server.displayName): could not save what the check found; nothing changed")
            return (nil, wasBound ? nil : .unbound)
        }
    }

    // MARK: Answers

    static func healthAnswer(_ service: SpeechServerService) -> ServerHealthAnswer {
        do {
            return .answered(try service.health().candidate)
        } catch SpeechServerError.networkClosed(let network) {
            return .closed(network == "tailscale" ? .tailscale : .lan)
        } catch SpeechServerError.blockedOnThisMac {
            return .blocked
        } catch {
            return .noAnswer
        }
    }

    /// Connect's probes: `/voices` (a `503` comes after the key check, so the
    /// key is good), then the empty `/stt`.
    static func keyCheck(_ service: SpeechServerService) -> ServerKeyCheck {
        do {
            do { _ = try service.voices(engine: nil) } catch SpeechServerError.unavailable {}
            try service.checkTranscriptionAccess()
            return .accepted
        } catch let error as SpeechServerError {
            switch error {
            case .unauthorized(let reason): return .refused(authReason: reason ?? "invalid_key")
            case .forbidden(let reason?): return .refused(authReason: reason)
            case .networkClosed(let network):
                return .failed(.networkClosed(network: network == "tailscale" ? .tailscale : .lan, why: "switch_off"))
            case .blockedOnThisMac: return .failed(.blockedHere)
            default: return .failed(.unreachable)
            }
        } catch {
            return .failed(.unreachable)
        }
    }

    static func infoAnswer(_ service: SpeechServerService) -> ServerInfoAnswer {
        do {
            return .report(try service.serverInfo())
        } catch let error as SpeechServerError {
            switch error {
            case .unauthorized(let reason): return .refused(authReason: reason ?? "invalid_key")
            case .forbidden(let reason?): return .refused(authReason: reason)
            case .serverError(status: 404, _), .badResponse: return .missing
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    /// The router's error for a round that found no path.
    static func failure(_ misses: [ServerPathMiss]) -> SpeechServerError {
        guard let last = misses.last else { return .unreachable }
        switch last.reason {
        case .networkClosed(let network, _): return .networkClosed(network: network.rawValue)
        case .blockedHere: return .blockedOnThisMac
        default: return .unreachable
        }
    }

    static func refusal(_ reason: String?) -> SpeechServerError {
        reason == "missing_scope" ? .forbidden(reason: reason) : .unauthorized(reason: reason)
    }

    private final class AnswerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [ServerPath: ServerHealthAnswer] = [:]
        func set(_ path: ServerPath, _ answer: ServerHealthAnswer) { lock.lock(); answers[path] = answer; lock.unlock() }
        var all: [ServerPath: ServerHealthAnswer] { lock.lock(); defer { lock.unlock() }; return answers }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func mark() { lock.lock(); value = true; lock.unlock() }
        var isMarked: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }
}

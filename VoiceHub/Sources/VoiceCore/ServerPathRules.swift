import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Speech servers (issue #80, design §2 "Connection rule"): how one server with
// several addresses is reached, all in one place so the Linux target replays
// it (the same idea as Visualizer's `PeerPathRules`, #139 / #142).
//
// - One **path round** tries a server's addresses step by step and stops at
//   the first that answers: Local network addresses all at once (connect
//   timeout 1 s), then Tailscale (3 s; skipped when this Mac has no
//   Tailscale address), then typed addresses a bound server does not report
//   (3 s).
// - Who answers (`runRound`): `/health` is open, so its `id` only names a
//   candidate. A bound entry sends its key only to a path whose `/health`
//   names its own server; an unbound entry runs the binding steps (key
//   probes, then `/server/info` with the same `id`) and never binds from
//   `/health` alone; an older server (no `id`) is legacy mode (#85).
// - Each failed path keeps one reason (`ServerPathReason`). A round fails
//   only when every path failed; a path that failed while another answered
//   is a grey note (`fallbackNote`), never the server's error.
// - Per network (`requestPlan`): requests use the path in use until a
//   network change, a wake or a failed connect; back on a known network the
//   first request uses that network's `last_path` at once.
// - Back to LAN (`lanRetryDue`): while the path in use is not on the local
//   network, its LAN addresses are asked again every minute.
//
// Nothing here touches the network, the preferences or the Keychain: the
// router (`SpeechServerPaths`) supplies the answers and saves the results.

/// One step of a path round, in the order a round takes them.
enum ServerPathStep: Int, Comparable, CaseIterable {
    /// Local network addresses (reported, found, or typed and reported).
    case localNetwork = 1
    /// Tailscale addresses (reported, found, or typed and reported).
    case tailscale = 2
    /// Typed addresses a bound server does not report (one it no longer lists).
    case typed = 3

    static func < (lhs: ServerPathStep, rhs: ServerPathStep) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The connect timeout of one `/health` dial on this step.
    var timeout: TimeInterval {
        switch self {
        case .localNetwork: return ServerPathRules.localNetworkTimeout
        case .tailscale, .typed: return ServerPathRules.tailscaleTimeout
        }
    }

    /// The label Settings shows for a path (EN key).
    var labelKey: String {
        switch self {
        case .localNetwork: return "Local network"
        case .tailscale: return "Tailscale"
        case .typed: return "Typed address"
        }
    }
}

/// One way to reach a server: one of its addresses, on one step.
struct ServerPath: Hashable {
    let host: String
    let step: ServerPathStep

    var network: ServerNetwork { .classify(host) }
}

/// Why one path did not answer (design §2, "Each failed path keeps one reason").
enum ServerPathReason: Equatable {
    /// The server's switch for that network is off (`403 network_closed`,
    /// #89), or `/server/info` reports it closed. `why` is the server's own
    /// reason when known (`switch_off`, `no_keys`, …).
    case networkClosed(network: ServerNetwork, why: String?)
    /// Timeout, refused, no route, or an answer that is not a Voice Hub's.
    case unreachable
    /// Another Voice Hub answers here: no key was sent to it.
    case otherDevice
    /// The path is on Tailscale and this Mac has no Tailscale address.
    case tailscaleOffHere
    /// This Mac's App Transport Security refused plain HTTP (-1022, #74).
    case blockedHere
    /// A bound entry's `/health` has no `id`, or `/server/info` did not
    /// confirm it (for an unbound entry: the binding steps did not verify).
    case unverified
    /// `401`/`403` from that path. `authReason` is a documented code
    /// (`revoked_key`, `expired_key`, `missing_scope`, …) or nil.
    case keyRefused(authReason: String?)

    /// The stable code (diagnostics, tests).
    var code: String {
        switch self {
        case .networkClosed: return "network_closed"
        case .unreachable: return "unreachable"
        case .otherDevice: return "other_device"
        case .tailscaleOffHere: return "tailscale_off_here"
        case .blockedHere: return "blocked_here"
        case .unverified: return "unverified"
        case .keyRefused: return "key_refused"
        }
    }
}

struct ServerPathMiss: Equatable {
    let path: ServerPath
    let reason: ServerPathReason
}

/// What `GET /health` at one path gave, as the round reads it.
enum ServerHealthAnswer: Equatable {
    /// A Voice Hub answered (a JSON object): who it says it is.
    case answered(ServerHealthCandidate)
    /// `403 network_closed` for that network (#89).
    case closed(ServerNetwork)
    /// This Mac refused to send (ATS, -1022).
    case blocked
    /// No answer, or none a Voice Hub gives.
    case noAnswer
}

/// The Connect probes with the entry's key (`/voices`, empty `/stt`).
enum ServerKeyCheck: Equatable {
    case accepted
    /// `401`/`403` (no key saved counts as `missing_key`, and nothing is sent).
    case refused(authReason: String?)
    /// No usable answer: the path is not usable for this reason.
    case failed(ServerPathReason)
}

/// `GET /server/info` with the entry's key.
enum ServerInfoAnswer: Equatable {
    case report(ServerInfoReport)
    case refused(authReason: String?)
    /// `404` or unreadable JSON: an older server.
    case missing
    /// No answer (timeout, dropped connection).
    case failed
}

/// The entry one round is about. Never the key itself.
struct ServerRoundEntry: Equatable {
    let addresses: [ServerAddressRecord]
    /// nil: unbound (migrated, older server, or not verified yet).
    let serverID: String?
}

/// What one round asks; the router answers with real requests, tests with
/// scripts. `health` gets every path of one step and dials them side by side.
struct ServerRoundIO {
    var health: ([ServerPath]) -> [ServerPath: ServerHealthAnswer]
    var checkKey: (ServerPath) -> ServerKeyCheck
    var serverInfo: (ServerPath) -> ServerInfoAnswer
    var isCancelled: () -> Bool = { false }
}

/// What one round gave.
struct ServerRoundResult: Equatable {
    enum Outcome: Equatable {
        /// The entry's own server answers at `via`: a bound entry whose
        /// `/health` names its server, or an unbound one that passed the
        /// binding steps there (`verified` holds the proof).
        case ready(via: ServerPath)
        /// An older server answers (no `id`, or `/server/info` missing):
        /// legacy mode, nothing is bound or learned.
        case olderServer(via: ServerPath)
        /// The key was refused. Ends the round of a bound entry; for an
        /// unbound one, every other path failed too.
        case keyRefused(at: ServerPath, authReason: String?)
        /// No path answered.
        case unreachable
        case cancelled
    }

    var outcome: Outcome
    /// Every path that failed, in the order tried (skipped Tailscale paths first
    /// among their step).
    var misses: [ServerPathMiss]
    /// `/server/info` confirmed the server: bind an unbound entry, learn for
    /// a bound one. nil when nothing was confirmed (nothing is written).
    var verified: VerifiedServerIdentity? = nil
    /// What that `/server/info` said the server offers, when it said.
    var offers: ServerInfoReport.Offers? = nil
    /// `linux` / `macos`, from `/server/info`, for the fix line.
    var platform: String? = nil
}

/// A network interface address of this Mac, for the network fingerprint.
struct ServerLocalInterface: Equatable {
    let name: String
    let address: String
    /// The prefix length of the netmask (IPv4: 0–32).
    let prefixLength: Int
    let isIPv4: Bool

    /// This machine's interface addresses (`getifaddrs`), loopback left out.
    static func current() -> [ServerLocalInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var result: [ServerLocalInterface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            guard let host = numericHost(address), let prefix = prefixLength(mask, family: family) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard ClientNetworkKind.classify(host) != .loopback else { continue }
            result.append(ServerLocalInterface(name: name, address: host, prefixLength: prefix,
                                               isIPv4: family == AF_INET))
        }
        return result
    }

    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = address.pointee.sa_family == sa_family_t(AF_INET)
            ? socklen_t(MemoryLayout<sockaddr_in>.size) : socklen_t(MemoryLayout<sockaddr_in6>.size)
        guard getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        let text = String(cString: buffer)
        // Link-local IPv6 comes back with its zone ("…%en0").
        return text.split(separator: "%").first.map(String.init)
    }

    private static func prefixLength(_ mask: UnsafeMutablePointer<sockaddr>, family: Int32) -> Int? {
        if family == AF_INET {
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr).nonzeroBitCount
            }
        }
        return mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer -> Int in
            withUnsafeBytes(of: pointer.pointee.sin6_addr) { bytes in bytes.reduce(0) { $0 + $1.nonzeroBitCount } }
        }
    }
}

/// The status a server's last round leaves (design §2 "Error only when all
/// fail"). Settings (#80 PR 4) shows it; the router keeps one per entry.
enum ServerPathStatus: Equatable {
    /// No round yet on this network.
    case notChecked
    /// The server answers at `via`. `misses`: paths tried before it, shown
    /// as a grey note only (`ServerPathRules.fallbackNote`).
    case ready(via: ServerPath, misses: [ServerPathMiss])
    /// An older server answers (legacy mode, design C7).
    case olderServer(via: ServerPath)
    case keyRefused(at: ServerPath, authReason: String?, bound: Bool)
    /// Every path failed: one error, one line per path tried, in order.
    case cantReach(misses: [ServerPathMiss])
}

enum ServerPathRules {
    /// Design §2: connect timeout of a Local network dial.
    static let localNetworkTimeout: TimeInterval = 1
    /// Design §2: connect timeout of a Tailscale or typed-address dial.
    static let tailscaleTimeout: TimeInterval = 3
    /// While the path in use is not on the local network, its LAN addresses
    /// are asked again this often (#96: every minute, so a Mac back on its
    /// home network leaves Tailscale within about a minute).
    static let lanRetryInterval: TimeInterval = 60
    /// The minute tick may fire up to 10 s late (`ServerNetworkWatcher`'s
    /// leeway), so two ticks can be 50 s apart: a check this much early
    /// still counts, or every other tick would be skipped.
    static let lanRetrySlack: TimeInterval = 15
    /// `NWPathMonitor` updates closer together than this start one round.
    static let networkChangeDebounce: TimeInterval = 2

    // MARK: Order

    /// A round's steps in order, each with its paths in saved order (one per
    /// host), and the Tailscale paths skipped because this Mac has no
    /// Tailscale address (`tailscaleOffHere`, never dialled).
    static func plan(_ entry: ServerRoundEntry, thisMacHasTailscale: Bool,
                     excluding excluded: Set<String> = []) -> (steps: [(ServerPathStep, [ServerPath])], skipped: [ServerPathMiss]) {
        let bound = entry.serverID != nil
        // A typed address the server also reports (or that was found) is
        // tried on its network's step; only one it no longer reports is "typed".
        let reported = Set(entry.addresses.filter { $0.source != .typed }.map(\.host))
        var seen = Set<String>()
        var byStep: [ServerPathStep: [ServerPath]] = [:]
        var skipped: [ServerPathMiss] = []
        for record in entry.addresses where !excluded.contains(record.host) && seen.insert(record.host).inserted {
            let step: ServerPathStep
            if bound, record.source == .typed, !reported.contains(record.host) {
                step = .typed
            } else {
                step = record.network == .tailscale ? .tailscale : .localNetwork
            }
            let path = ServerPath(host: record.host, step: step)
            if path.network == .tailscale, !thisMacHasTailscale {
                skipped.append(ServerPathMiss(path: path, reason: .tailscaleOffHere))
                continue
            }
            byStep[step, default: []].append(path)
        }
        let steps = ServerPathStep.allCases.compactMap { step in byStep[step].map { (step, $0) } }
        return (steps, skipped)
    }

    // MARK: One round

    /// Runs one path round for `entry` (see the file's note). `io` answers
    /// each request; this function decides who answers and what it proves.
    static func runRound(_ entry: ServerRoundEntry, thisMacHasTailscale: Bool, io: ServerRoundIO,
                         excluding excluded: Set<String> = [],
                         onlySteps: Set<ServerPathStep>? = nil) -> ServerRoundResult {
        let plan = plan(entry, thisMacHasTailscale: thisMacHasTailscale, excluding: excluded)
        var misses: [ServerPathMiss] = []
        var skipped = plan.skipped
        // The first refusal an unbound entry met; its other paths still go on.
        var refusal: (path: ServerPath, authReason: String?)?
        func miss(_ path: ServerPath, _ reason: ServerPathReason) { misses.append(ServerPathMiss(path: path, reason: reason)) }
        let byStep = Dictionary(plan.steps, uniquingKeysWith: { first, _ in first })
        for step in ServerPathStep.allCases {
            if let onlySteps, !onlySteps.contains(step) { continue }
            // Skipped Tailscale paths read in place, in the step they belong to.
            misses += skipped.filter { $0.path.step == step }
            skipped.removeAll { $0.path.step == step }
            guard let paths = byStep[step] else { continue }
            if io.isCancelled() { return ServerRoundResult(outcome: .cancelled, misses: misses) }
            let answers = io.health(paths)
            for path in paths {
                if io.isCancelled() { return ServerRoundResult(outcome: .cancelled, misses: misses) }
                switch answers[path] ?? .noAnswer {
                case .noAnswer: miss(path, .unreachable)
                case .blocked: miss(path, .blockedHere)
                case .closed(let network): miss(path, .networkClosed(network: network, why: "switch_off"))
                case .answered(let candidate):
                    if let bound = entry.serverID {
                        // Bound: the key goes only to its own server.
                        guard case .candidate(let id) = candidate else { miss(path, .unverified); continue }
                        guard id == bound else { miss(path, .otherDevice); continue }
                        switch io.serverInfo(path) {
                        case .report(let report):
                            guard case .success(let verified) = VerifiedServerIdentity.verify(health: candidate, info: report) else {
                                miss(path, .unverified)
                                continue
                            }
                            return ServerRoundResult(outcome: .ready(via: path), misses: misses + skipped, verified: verified,
                                                     offers: report.offers, platform: report.platform)
                        case .refused(let reason):
                            // Every path reaches the same server and key list.
                            miss(path, .keyRefused(authReason: reason))
                            return ServerRoundResult(outcome: .keyRefused(at: path, authReason: reason),
                                                     misses: misses + skipped)
                        case .missing, .failed:
                            // The path answers; what was learned stays.
                            return ServerRoundResult(outcome: .ready(via: path), misses: misses + skipped)
                        }
                    }
                    // Unbound.
                    guard case .candidate = candidate else {
                        return ServerRoundResult(outcome: .olderServer(via: path), misses: misses + skipped)
                    }
                    switch io.checkKey(path) {
                    case .refused(let reason):
                        // An unbound entry can't tell a revoked key from another
                        // server at a reassigned address: nothing is bound, the
                        // candidate is dropped, the other paths still go on.
                        miss(path, .keyRefused(authReason: reason))
                        if refusal == nil { refusal = (path, reason) }
                        continue
                    case .failed(let reason):
                        miss(path, reason)
                        continue
                    case .accepted:
                        break
                    }
                    switch io.serverInfo(path) {
                    case .report(let report):
                        switch VerifiedServerIdentity.verify(health: candidate, info: report) {
                        case .success(let verified):
                            return ServerRoundResult(outcome: .ready(via: path), misses: misses + skipped, verified: verified,
                                                     offers: report.offers, platform: report.platform)
                        case .failure:
                            miss(path, .otherDevice)
                        }
                    case .missing:
                        // `404` or unreadable: still an older server, never bound.
                        return ServerRoundResult(outcome: .olderServer(via: path), misses: misses + skipped)
                    case .refused, .failed:
                        miss(path, .unverified)
                    }
                }
            }
        }
        misses += skipped
        if let refusal {
            return ServerRoundResult(outcome: .keyRefused(at: refusal.path, authReason: refusal.authReason), misses: misses)
        }
        return ServerRoundResult(outcome: .unreachable, misses: misses)
    }

    /// The status a round leaves.
    static func status(after result: ServerRoundResult, bound: Bool, previous: ServerPathStatus) -> ServerPathStatus {
        switch result.outcome {
        case .ready(let via): return .ready(via: via, misses: result.misses)
        case .olderServer(let via): return .olderServer(via: via)
        case .keyRefused(let at, let reason): return .keyRefused(at: at, authReason: reason, bound: bound)
        case .unreachable: return .cantReach(misses: result.misses)
        case .cancelled: return previous
        }
    }

    /// The status after a LAN re-check (`lanRetryDue`): a LAN answer takes
    /// over; anything else leaves the status as it was (a LAN that is still
    /// down while Tailscale answers is never an error).
    static func status(afterLANCheck result: ServerRoundResult, previous: ServerPathStatus) -> ServerPathStatus {
        guard case .ready(let via) = result.outcome, via.step == .localNetwork else { return previous }
        return .ready(via: via, misses: [])
    }

    // MARK: Per network

    /// A network fingerprint: the primary interface's name and its IPv4
    /// subnet (`en0|198.51.100.0/24`), never an SSID (that needs Location
    /// access). `primary`: the interface the system routes through (Mac:
    /// `NWPath.availableInterfaces.first`); when it has no such address (nil,
    /// or a tunnel such as Tailscale's own) the first interface with an IPv4
    /// address that is not Tailscale counts. nil when none has one.
    static func fingerprint(primary: String?, interfaces: [ServerLocalInterface]) -> String? {
        let candidates = interfaces.filter { $0.isIPv4 && ClientNetworkKind.classify($0.address) != .tailscale }
        guard let chosen = candidates.first(where: { $0.name == primary }) ?? candidates.first,
              let subnet = ipv4Subnet(chosen.address, prefix: chosen.prefixLength) else { return nil }
        let value = "\(chosen.name)|\(subnet)"
        return ServerNetworkPath.isValidFingerprint(value) ? value : nil
    }

    /// `198.51.100.0/24` for `198.51.100.7` and 24.
    static func ipv4Subnet(_ address: String, prefix: Int) -> String? {
        let parts = address.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }), (0...32).contains(prefix) else { return nil }
        let value = parts.reduce(UInt32(0)) { $0 << 8 | $1 }
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix)
        let network = value & mask
        let octets = [24, 16, 8, 0].map { String((network >> UInt32($0)) & 0xff) }
        return octets.joined(separator: ".") + "/\(prefix)"
    }

    /// This Mac has a Tailscale address (`ClientNetworkKind.classify`).
    static func hasTailscale(_ interfaces: [ServerLocalInterface]) -> Bool {
        interfaces.contains { ClientNetworkKind.classify($0.address) == .tailscale }
    }

    /// How a request of a bound entry picks its path.
    enum RequestPlan: Equatable {
        /// The path a round verified on this network: use it.
        case use(ServerPath)
        /// The host that answered last on this network: use it at once, and
        /// run a round next to it (design §2 "Network change").
        case remembered(ServerPath)
        /// Nothing known on this network: run a round first.
        case round
    }

    /// - `verified`: the path the last round on `verifiedOn` found, if any.
    /// - `lastPath`: the entry's saved `last_path`.
    static func requestPlan(_ entry: ServerRoundEntry, fingerprint: String?, thisMacHasTailscale: Bool,
                            verified: ServerPath?, verifiedOn: String?,
                            lastPath: [ServerNetworkPath]) -> RequestPlan {
        let usable = plan(entry, thisMacHasTailscale: thisMacHasTailscale).steps.flatMap(\.1)
        if let verified, verifiedOn == fingerprint, usable.contains(verified) { return .use(verified) }
        if let fingerprint, let host = lastPath.first(where: { $0.fingerprint == fingerprint })?.host,
           let path = usable.first(where: { $0.host == host }) {
            return .remembered(path)
        }
        return .round
    }

    /// While the path in use is not on the local network, and the entry has
    /// a LAN address to go back to, ask the LAN again every minute.
    static func lanRetryDue(_ entry: ServerRoundEntry, inUse: ServerPath?, lastLANCheck: Date?, now: Date) -> Bool {
        guard let inUse, inUse.step != .localNetwork,
              !plan(entry, thisMacHasTailscale: true).steps.filter({ $0.0 == .localNetwork }).isEmpty else { return false }
        guard let lastLANCheck else { return true }
        return now.timeIntervalSince(lastLANCheck) >= lanRetryInterval - lanRetrySlack
    }

    // MARK: Words

    /// "Local network: no answer, using Tailscale" (grey note) after a round
    /// that answered on a path other than the first it tried; nil when the
    /// first path tried answered.
    static func fallbackNote(_ status: ServerPathStatus) -> String? {
        guard case .ready(let via, let misses) = status, let first = misses.first(where: { $0.path.step < via.step }) else {
            return nil
        }
        let words: String
        switch first.reason {
        case .networkClosed: words = L("sharing is off")
        case .keyRefused: words = L("key refused")
        case .otherDevice: words = L("a different device answers")
        case .tailscaleOffHere: words = L("Tailscale is off on this Mac")
        case .blockedHere: words = L("blocked on this Mac")
        case .unverified: words = L("not confirmed")
        case .unreachable: words = L("no answer")
        }
        return L("%@: %@, using %@", L(first.path.step.labelKey), words, L(via.step.labelKey))
    }

    /// The words for one failed path (design §2 table, C2/C3), with the
    /// server's name. `platform` picks the fix line of a closed network.
    static func reasonText(_ reason: ServerPathReason, server name: String, platform: String?, bound: Bool,
                           host: String) -> String {
        switch reason {
        case .networkClosed(let network, _):
            return network == .tailscale ? L("Tailscale sharing is off on %@", name) : L("Local network sharing is off on %@", name)
        case .unreachable: return L("No answer")
        case .otherDevice: return L("A different device answers here")
        case .tailscaleOffHere: return L("Tailscale is off on this Mac")
        case .blockedHere: return L("This Mac blocked the connection")
        case .unverified: return L("Can't confirm this is %@. If it was downgraded, update Voice Hub there.", name)
        case .keyRefused(let authReason):
            guard bound else { return L("Key refused at %@. The key was revoked, or another server answers at this address.", host) }
            switch authReason {
            case "revoked_key"?: return L("Key refused: revoked")
            case "expired_key"?: return L("Key refused: expired")
            case "missing_scope"?: return L("Key refused: no speech-to-text or read-aloud access")
            default: return L("Key refused")
            }
        }
    }

    /// The fix for a closed network (design §2 "Fix line"), or nil for any
    /// other reason. A Mac server is fixed in its Settings; any other (Linux,
    /// or not reported) with the `voice-hub` command, which both have.
    static func fixLine(_ reason: ServerPathReason, server name: String, platform: String?) -> String? {
        guard case .networkClosed(let network, let why) = reason else { return nil }
        if why == "no_keys" { return L("On %@, create a key first.", name) }
        guard why == nil || why == "switch_off" else { return nil }
        if platform == "macos" {
            return network == .tailscale
                ? L("On %@, turn on Tailscale in Settings → Local API.", name)
                : L("On %@, turn on Local network in Settings → Local API.", name)
        }
        return network == .tailscale
            ? L("On %@ run: voice-hub --yes network tailscale on", name)
            : L("On %@ run: voice-hub --yes network lan on", name)
    }

    /// One line per path tried, in order (design C3): "Local network
    /// 192.0.2.10: no answer (1 s)", the fix line after a closed network.
    static func pathLines(_ misses: [ServerPathMiss], server name: String, platform: String?, bound: Bool) -> [String] {
        misses.map { miss in
            var words = reasonText(miss.reason, server: name, platform: platform, bound: bound, host: miss.path.host)
            if miss.reason == .unreachable { words = L("%@ (%@ s)", words, String(Int(miss.path.step.timeout))) }
            if let fix = fixLine(miss.reason, server: name, platform: platform) { words += ". " + fix }
            return L("%@ %@: %@", L(miss.path.step.labelKey), miss.path.host, words)
        }
    }

    /// The one error when every path failed: "Can't reach speech-box. Tried,
    /// in order: …" with every path. nil while any path answers.
    static func failureText(_ status: ServerPathStatus, server name: String, platform: String?, bound: Bool) -> String? {
        guard case .cantReach(let misses) = status else { return nil }
        let lines = pathLines(misses, server: name, platform: platform, bound: bound)
        guard !lines.isEmpty else { return L("Can't reach %@.", name) }
        return L("Can't reach %@. Tried, in order: %@", name, lines.joined(separator: "; "))
    }
}

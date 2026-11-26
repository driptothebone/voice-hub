import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Found on this network (#80 PR 5, #96; design §3): a Voice Hub server
/// advertises `_voicehub._tcp` while its Local network switch is on and
/// open (a usable key, or a pairing code waiting). The TXT record holds
/// `id`, `name`, `platform`, `v` and, while a code waits, `pair=1`; never an
/// address beyond the record itself, never a secret. Being found grants
/// nothing: a pairing code or a key is still needed.
///
/// The Mac's listener advertises it itself (`VoiceModelsServer.advertise`);
/// the Linux server runs `avahi-publish-service` (`AvahiAdvertiser`). The
/// decisions are Foundation only, tested on Linux.
enum ServerDiscovery {
    static let serviceType = "_voicehub._tcp"
    /// `v` in the TXT record: what a client may expect of `/health` and `/pair`.
    static let apiVersion = "1"
    /// A TXT value is at most 255 bytes with its key; names stay far below.
    static let maximumValueBytes = 200

    struct Advert: Equatable {
        /// The Bonjour instance name: the server's own name.
        let name: String
        let port: Int
        let txt: [String: String]
    }

    /// `network status` → `discovery`.
    enum State: String, Equatable {
        /// Advertised on the local network.
        case on
        /// Not advertised: the Local network switch is off or closed.
        case off
        /// It should be, but this machine can't (Linux without Avahi).
        case unavailable
    }

    /// What to advertise now, or nil: only while the listener is up and
    /// bound open on the Local network (`bound` is the scope it is bound for).
    static func advert(server: VoiceAppState.ServerSelf, port: Int, bound: ServerBindScope?, listenerReady: Bool,
                       pairing: Bool) -> Advert? {
        guard listenerReady, let bound, bound.lan, let id = server.id, (1...65535).contains(port) else { return nil }
        let name = server.name.flatMap { clip($0) } ?? "Voice Hub"
        return Advert(name: name, port: port, txt: txt(id: id, name: name, platform: server.platform, pairing: pairing))
    }

    static func txt(id: String, name: String, platform: String, pairing: Bool) -> [String: String] {
        var record = ["id": id, "name": clip(name) ?? "Voice Hub", "platform": platform, "v": apiVersion]
        if pairing { record["pair"] = "1" }
        return record
    }

    /// `avahi-publish-service <name> _voicehub._tcp <port> k=v…`, the TXT
    /// entries sorted so the same advert always gives the same arguments.
    static func avahiArguments(_ advert: Advert) -> [String] {
        [advert.name, serviceType, String(advert.port)] + advert.txt.keys.sorted().map { "\($0)=\(advert.txt[$0]!)" }
    }

    /// At most `maximumValueBytes` UTF-8 bytes, cut on a character boundary.
    private static func clip(_ text: String) -> String? {
        var out = ""
        for character in text where !character.isNewline {
            guard out.utf8.count + String(character).utf8.count <= maximumValueBytes else { break }
            out.append(character)
        }
        return out.isEmpty ? nil : out
    }
}

/// A server found on this network, as the Add form lists it (B1).
struct FoundServer: Equatable {
    /// The server ID (canonical UUID): who the pairing code may go to.
    let serverID: String
    let name: String
    /// `linux` or `macos`; nil when missing or unknown.
    let platform: String?
    /// A pairing code is waiting there (`pair=1`).
    let pairing: Bool
    /// The numeric address it resolved to, once known.
    var host: String?
    var port: Int?

    /// From a TXT record and the Bonjour instance name; nil without a UUID `id`.
    static func parse(txt: [String: String], serviceName: String) -> FoundServer? {
        guard let id = txt["id"].flatMap(ServerInfoReport.canonicalID) else { return nil }
        let name = txt["name"].flatMap(ServerIdentity.clean) ?? ServerIdentity.clean(serviceName) ?? L("Speech server")
        let platform = txt["platform"].flatMap { ["linux", "macos"].contains($0) ? $0 : nil }
        return FoundServer(serverID: id, name: name, platform: platform, pairing: txt["pair"] == "1")
    }

    /// "Linux" / "Mac" for the list.
    var platformLabel: String? {
        switch platform {
        case "linux": return "Linux"
        case "macos": return "Mac"
        default: return nil
        }
    }
}

/// Linux: `avahi-publish-service` as a child process while the Local
/// network is open (design §6 PR 5). None when Avahi is missing:
/// `network status` says `discovery: unavailable`. A child that dies (the
/// daemon restarted) is started again at most every `retryInterval`.
final class AvahiAdvertiser {
    /// A running child; `stop` ends it.
    struct Child {
        let isRunning: () -> Bool
        let stop: () -> Void
    }

    static let retryInterval: TimeInterval = 30

    private let executable: String?
    private let launch: (String, [String]) -> Child?
    private let now: () -> Date
    private let log: (String) -> Void
    private var current: (advert: ServerDiscovery.Advert, child: Child)?
    private var lastLaunch: Date?
    private var lastWanted: ServerDiscovery.Advert?

    init(executable: String? = AvahiAdvertiser.findExecutable(),
         launch: @escaping (String, [String]) -> Child? = AvahiAdvertiser.launchProcess,
         now: @escaping () -> Date = Date.init,
         log: @escaping (String) -> Void = { _ in }) {
        self.executable = executable
        self.launch = launch
        self.now = now
        self.log = log
    }

    deinit { current?.child.stop() }

    /// Advertise `advert` (nil: nothing). Cheap when nothing changed: call it
    /// every second. Returns what `network status` reports.
    @discardableResult
    func update(_ advert: ServerDiscovery.Advert?) -> ServerDiscovery.State {
        guard let advert else {
            if let current { current.child.stop(); log("Discovery: stopped advertising on the local network") }
            current = nil
            lastWanted = nil
            return .off
        }
        guard let executable else { return .unavailable }
        if let current, current.advert == advert, current.child.isRunning() { return .on }
        if let current {
            current.child.stop()
            self.current = nil
        }
        // A child that keeps dying is not restarted every second.
        if lastWanted == advert, let lastLaunch, now().timeIntervalSince(lastLaunch) < Self.retryInterval {
            return .unavailable
        }
        lastWanted = advert
        lastLaunch = now()
        guard let child = launch(executable, ServerDiscovery.avahiArguments(advert)) else {
            log("Discovery: could not start avahi-publish-service")
            return .unavailable
        }
        current = (advert, child)
        log("Discovery: advertising \(advert.name) on the local network, port \(advert.port)"
            + (advert.txt["pair"] == "1" ? ", a pairing code waits" : ""))
        return .on
    }

    func stop() { update(nil) }

    /// The first `avahi-publish-service` on PATH or in the usual places.
    static func findExecutable(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin"]
        for directory in path where !directory.isEmpty {
            let candidate = (directory as NSString).appendingPathComponent("avahi-publish-service")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func launchProcess(_ executable: String, _ arguments: [String]) -> Child? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            #if os(Linux)
            try ProcessLaunch.run(process)
            #else
            try process.run()
            #endif
        } catch {
            return nil
        }
        return Child(isRunning: { process.isRunning }, stop: {
            guard process.isRunning else { return }
            // SIGKILL, not terminate(): voice-hub-server ignores SIGTERM (it
            // shuts down through its own signal source) and a child inherits
            // that. Avahi withdraws the service when its client goes away.
            kill(process.processIdentifier, SIGKILL)
            // Reap it off the caller's queue.
            DispatchQueue.global(qos: .utility).async { process.waitUntilExit() }
        })
    }
}

/// How looking on this network goes (B1–B3).
enum ServerBrowseState: Equatable {
    case looking
    /// Browsing works; the list is what is there now.
    case ready
    /// macOS refused Local Network access to Voice Hub (B3).
    case denied
    case failed
}

/// Looks for `_voicehub._tcp` while the Add form is open (`ServerBrowser`
/// on the Mac). Calls back on any queue with every server found so far.
protocol ServerBrowsing: AnyObject {
    func start(_ changed: @escaping ([FoundServer], ServerBrowseState) -> Void)
    func stop()
}

import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(AppKit)
import AppKit
#endif

// Speech servers (issue #80 PR 3, design §2 "Network change"): what tells the
// path rules that this Mac's network changed. `NWPathMonitor` updates,
// debounced 2 s, and a wake from sleep start a new round for every server
// (`SpeechServerPaths.networkChanged`); a once-a-minute tick runs the LAN
// re-checks that are due (every minute) and rounds for servers not checked
// on this network yet (`SpeechServerPaths.maintenance`).
//
// The decisions (debounce, what a change and a tick call) are Foundation only
// and tested on Linux; only `start()` touches Network.framework and AppKit.

final class ServerNetworkWatcher {
    /// How often the tick runs.
    static let tickInterval: TimeInterval = 60

    private let debounce: TimeInterval
    private let changed: () -> Void
    private let tick: () -> Void
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: DispatchWorkItem?
    private var started = false
    #if canImport(Network)
    private var monitor: NWPathMonitor?
    #endif
    private var timer: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?

    /// - `changed`: a network change settled or the Mac woke (on `queue`).
    /// - `tick`: every `tickInterval` (on `queue`).
    init(debounce: TimeInterval = ServerPathRules.networkChangeDebounce,
         queue: DispatchQueue = DispatchQueue(label: "voicehub.server-network-watcher", qos: .utility),
         changed: @escaping () -> Void, tick: @escaping () -> Void) {
        self.debounce = debounce
        self.queue = queue
        self.changed = changed
        self.tick = tick
    }

    deinit {
        timer?.cancel()
        if let wakeObserver {
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            #endif
        }
        #if canImport(Network)
        monitor?.cancel()
        #endif
    }

    // MARK: Decisions (any platform)

    /// The interface the system routes through now (`NWPath`), for the
    /// network fingerprint. Read by `currentEnvironment`.
    private static let primaryLock = NSLock()
    private static var primary: String?

    static var primaryInterface: String? {
        primaryLock.lock(); defer { primaryLock.unlock() }
        return primary
    }

    /// This Mac's network as the path rules see it: the fingerprint of the
    /// primary interface's IPv4 subnet, and whether it has a Tailscale address.
    static func currentEnvironment(interfaces: [ServerLocalInterface] = ServerLocalInterface.current(),
                                   primary: String? = primaryInterface) -> SpeechServerPaths.Environment {
        SpeechServerPaths.Environment(fingerprint: ServerPathRules.fingerprint(primary: primary, interfaces: interfaces),
                                      hasTailscale: ServerPathRules.hasTailscale(interfaces))
    }

    /// A path update: remember its primary interface, and call `changed`
    /// once the updates have been quiet for `debounce` seconds.
    func pathUpdated(primary: String?) {
        Self.primaryLock.lock()
        Self.primary = primary
        Self.primaryLock.unlock()
        let work = DispatchWorkItem { [weak self] in self?.changed() }
        lock.lock()
        pending?.cancel()
        pending = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// A wake from sleep: a new round at once (the path in use is no
    /// longer trusted, even on the same network).
    func woke() {
        lock.lock()
        pending?.cancel()
        pending = nil
        lock.unlock()
        queue.async { [changed] in changed() }
    }

    // MARK: The Mac app

    /// Starts watching (once): `NWPathMonitor`, wake notifications and the
    /// tick. The monitor's first update starts the first rounds.
    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        #if canImport(Network)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.pathUpdated(primary: path.availableInterfaces.first?.name)
        }
        monitor.start(queue: queue)
        self.monitor = monitor
        #endif
        #if canImport(AppKit)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in self?.woke() }
        #endif
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval, leeway: .seconds(10))
        timer.setEventHandler { [tick] in tick() }
        timer.resume()
        self.timer = timer
    }
}

#if canImport(Security)
extension ServerNetworkWatcher {
    /// The app's watcher, feeding `SpeechServerRouter.shared`'s path rules.
    /// Started by `VoiceAppDelegate` at launch (never by tests or RenderCheck).
    static let shared = ServerNetworkWatcher(
        changed: { SpeechServerRouter.shared.paths?.networkChanged() },
        tick: { SpeechServerRouter.shared.paths?.maintenance() })
}
#endif

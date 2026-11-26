import AppKit

/// Closes the menu-bar popover the way native menu extras close (tic-tools
/// suite fix, 2026-10-05). A `.transient` popover only closes on clicks in
/// our own app or when we deactivate, and clicking another accessory app's
/// menu-bar item (Visualizer, Snippet Bar) does neither, so both panels
/// stayed open. While the popover is open this:
///
/// 1. watches mouse-downs in OTHER apps (a global monitor sees only those,
///    and needs no Accessibility permission) and closes on any of them, which
///    covers other menu-bar items and the desktop. Clicks inside Voice Hub,
///    its Recent list, menus and fields are local events and never reach it;
/// 2. tells the other tic-tools apps it opened (`panelDidOpenName`, object =
///    our bundle id, delivered immediately), and closes when one of THEM
///    announces that it opened. Our own announcement comes back to us too and
///    is ignored.
///
/// The Dock-mode window is not a menu-bar panel and is never closed by this.
final class MenuBarPanelCloser: NSObject {
    static let panelDidOpenName = Notification.Name("com.tictools.menubar.panelDidOpen")
    static let mouseDownEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    typealias InstallMonitor = (@escaping () -> Void) -> Any?
    typealias RemoveMonitor = (Any) -> Void

    let bundleID: String
    private let center: NotificationCenter
    private let announce: (String) -> Void
    private let installMonitor: InstallMonitor
    private let removeMonitor: RemoveMonitor
    private let close: () -> Void
    private var monitor: Any?
    private var observing = false
    private var lifecycleObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private(set) var isOpen = false

    var isMonitoring: Bool { monitor != nil }

    /// Whether an announcement from `sender` should close our panel: any
    /// other app's, never our own echo.
    static func shouldClose(forPanelOpenedBy sender: String?, ownBundleID: String) -> Bool {
        sender != ownBundleID
    }

    /// The app's own wiring; tests inject a plain center and fake monitors.
    convenience init(bundleID: String = Bundle.main.bundleIdentifier ?? "com.driptothebone.voicehub",
                     close: @escaping () -> Void) {
        let distributed = DistributedNotificationCenter.default()
        self.init(bundleID: bundleID, center: distributed,
                  announce: { id in
                      distributed.postNotificationName(MenuBarPanelCloser.panelDidOpenName, object: id,
                                                       userInfo: nil, deliverImmediately: true)
                  },
                  installMonitor: { handler in
                      NSEvent.addGlobalMonitorForEvents(matching: MenuBarPanelCloser.mouseDownEvents) { _ in handler() }
                  },
                  removeMonitor: { NSEvent.removeMonitor($0) },
                  close: close)
    }

    init(bundleID: String, center: NotificationCenter, announce: @escaping (String) -> Void,
         installMonitor: @escaping InstallMonitor, removeMonitor: @escaping RemoveMonitor,
         close: @escaping () -> Void) {
        self.bundleID = bundleID
        self.center = center
        self.announce = announce
        self.installMonitor = installMonitor
        self.removeMonitor = removeMonitor
        self.close = close
        super.init()
    }

    deinit {
        if let monitor { removeMonitor(monitor) }
        if observing { center.removeObserver(self) }
        for (owner, token) in lifecycleObservers { owner.removeObserver(token) }
    }

    /// Listen for the other apps' announcements (once, at launch).
    func startObserving() {
        guard !observing else { return }
        observing = true
        if let distributed = center as? DistributedNotificationCenter {
            // Accessory apps are usually inactive; never hold the message back.
            distributed.addObserver(self, selector: #selector(otherPanelDidOpen(_:)), name: Self.panelDidOpenName,
                                    object: nil, suspensionBehavior: .deliverImmediately)
        } else {
            center.addObserver(self, selector: #selector(otherPanelDidOpen(_:)), name: Self.panelDidOpenName,
                               object: nil)
        }
        // 1.6.53 (owner report: the dropdown stayed open after switching apps
        // or after wake, and its buttons then did nothing): the click monitor
        // misses ⌘-Tab, focus taken by another app and sleep, so the popover
        // also closes when Voice Hub stops being active and on wake.
        let local = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        lifecycleObservers = [
            (local, local.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.closeIfOpen()
            }),
            (workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.closeIfOpen()
            }),
            // A menu-bar panel may open without making Voice Hub active, so
            // "resign active" alone misses a switch: any other app activating
            // closes it too.
            (workspace, workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard let self, activated != self.bundleID else { return }
                self.closeIfOpen()
            }),
        ]
    }

    /// The popover just opened: watch outside clicks and announce it.
    func panelDidOpen() {
        isOpen = true
        if monitor == nil {
            monitor = installMonitor { [weak self] in
                DispatchQueue.main.async { self?.closeIfOpen() }
            }
        }
        announce(bundleID)
    }

    /// The popover closed, by any path: stop watching.
    func panelDidClose() {
        isOpen = false
        if let monitor { removeMonitor(monitor) }
        monitor = nil
    }

    @objc private func otherPanelDidOpen(_ note: Notification) {
        guard Self.shouldClose(forPanelOpenedBy: note.object as? String, ownBundleID: bundleID) else { return }
        if Thread.isMainThread { closeIfOpen() } else { DispatchQueue.main.async { self.closeIfOpen() } }
    }

    private func closeIfOpen() {
        guard isOpen else { return }
        isOpen = false // coalesce: two closes in one turn must not reopen it
        close()
    }
}

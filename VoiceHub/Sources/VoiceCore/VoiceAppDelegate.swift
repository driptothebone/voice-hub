import AppKit
import Combine
import SwiftUI
import TicToolsTheme
import VoiceHubControl

public final class VoiceAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    public override init() { super.init() }

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    /// Closes the popover on outside clicks and when another tic-tools
    /// menu-bar panel opens (MenuBarPanelCloser).
    private var panelCloser: MenuBarPanelCloser?
    private var appState: VoiceAppState!
    private var cancellables = Set<AnyCancellable>()
    private var animationTimer: Timer?
    private var animationFrame = 0
    private var animationFrames: [NSImage] = []
    /// The theme + colour switch the icon was last drawn for (nil = not yet).
    private var shownIconStyle: MenuBarIconStyle?
    private var standardImageScaling: NSImageScaling = .scaleProportionallyDown
    private var mainWindow: NSWindow?
    #if DEBUG
    private var navigationFixture = false
    /// Calls the same navigation/window/content path without app startup or
    /// foreground activation. Own fixture windows stay invisible/noninteractive.
    func prepareNavigationFixture(state: VoiceAppState) {
        precondition(NSApp.activationPolicy() == .prohibited)
        navigationFixture = true
        appState = state
        popover = NSPopover()
        appState.revealDashboard = { [weak self] in self?.showMainWindow() }
    }
    var navigationFixtureWindow: NSWindow? { mainWindow }
    func closeNavigationFixture() {
        mainWindow?.orderOut(nil)
        mainWindow?.close()
        mainWindow = nil
        appState?.revealDashboard = nil
    }
    #endif
    /// The Dock / menu-bar choice last applied (nil = not yet).
    private var appliedSurfaces: InterfaceSurfaces?
    /// The local control channel the voice-hub command talks to.
    private var controlService: AppControlService?
    /// A `voicehub://pair` link that arrived before launch finished (#96).
    private var launchPairingLink: URL?

    public func applicationWillFinishLaunching(_ notification: Notification) {
        // One running copy: a second launch shows the first and quits.
        TicToolsSingleInstance.handOffIfAlreadyRunning()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        appState = VoiceAppState()
        appState.revealDashboard = { [weak self] in self?.showMainWindow() }
        // Started here, never in VoiceAppState.init: RenderCheck and tests
        // build a VoiceAppState and must not open the control socket.
        controlService = AppControlService(appState: appState)
        controlService?.start()
        // Speech servers (#80): network changes, wakes and the LAN re-check
        // tick for the path rules. Here only, never in tests or RenderCheck.
        ServerNetworkWatcher.shared.start()
        // Special keys as shortcuts (#6): mapped while Voice Hub runs. Here
        // only, never in tests or RenderCheck.
        appState.startSpecialKeyMapping(HIDUserKeyMapping())
        linkCommandLineTool()

        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.action = #selector(togglePopover)
            button.target = self
            standardImageScaling = button.imageScaling
        }
        refreshIconStyle()

        popover = NSPopover()
        // Initial size only — the hosting controller below drives the real
        // size from SwiftUI's fitting height so the popover hugs its content
        // (no dead space below the cards) and grows/shrinks as rows appear.
        popover.contentSize = NSSize(width: 660, height: 420)
        popover.behavior = .transient
        // A menu extra must toggle synchronously. During an animated close,
        // isShown stays true and the next fast click closes again instead of
        // reopening (Snippet Bar's native MenuBarExtra has no such transition).
        popover.animates = false
        let host = NSHostingController(
            rootView: VoicePopover().environmentObject(appState)
        )
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.delegate = self
        panelCloser = MenuBarPanelCloser { [weak self] in self?.popover.performClose(nil) }
        panelCloser?.startObserving()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(dismissPopover),
            name: .dismissPopover,
            object: nil
        )

        observeState()

        // Dock icon + window and the menu-bar icon. The sink reads the state
        // after the change has settled (@Published emits in willSet, and the
        // invariant may flip the other switch right after), never the
        // transient both-off value.
        appState.$showInDock.combineLatest(appState.$showInMenuBar)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySurfaces() }
            .store(in: &cancellables)
        applySurfaces()
        // Finder/Spotlight launches reveal the full app even with both icons
        // off. `app launch` explicitly opts into background-only startup.
        if ProcessInfo.processInfo.environment["VOICEHUB_BACKGROUND_LAUNCH"] != "1" {
            showMainWindow()
        }

        if let url = launchPairingLink {
            launchPairingLink = nil
            openPairingLink(url)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            _ = VoiceAppDelegate.cachedWaveFrames
            _ = VoiceAppDelegate.cachedTranscribeFrames
            _ = VoiceAppDelegate.cachedSpeakerFrames
        }
    }

    /// Removes the control socket so the voice-hub command sees at once that
    /// Voice Hub is gone, and Voice Hub's special-key mapping (#6), so those
    /// keys do their macOS function again.
    public func applicationWillTerminate(_ notification: Notification) {
        controlService?.stop()
        appState?.stopSpecialKeyMapping()
    }

    // MARK: - Dock and menu-bar icons (InterfaceSurfaces)

    /// Dock on: `.regular` (Dock icon + window). Dock off: `.accessory`
    /// (menu bar only, the default). Menu bar off hides the status item
    /// without quitting. The window comes forward when the Dock turns on, and
    /// when the menu-bar icon goes away, so the app stays in sight.
    private func applySurfaces() {
        let surfaces = InterfaceSurfaces(dock: appState.showInDock, menuBar: appState.showInMenuBar)
        guard surfaces != appliedSurfaces else { return }
        appliedSurfaces = surfaces

        NSApp.setActivationPolicy(surfaces.activationPolicy)
        if !surfaces.menuBar { popover.performClose(nil) }
        statusItem.isVisible = surfaces.menuBar
        appState.setRetroMeterVisible(surfaces.menuBar, surface: "menubar")
        updateIcon()

        // Presence switches never open or close the independent window.
    }

    @objc func openMainWindow() {
        appState.openDashboard()
    }

    private func showMainWindow() {
        popover?.performClose(nil)
        if mainWindow == nil {
            let host = NSHostingController(rootView: VoicePopover(hostedInWindow: true).environmentObject(appState))
            let window = NSWindow(contentViewController: host)
            window.title = "Voice Hub"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(DashboardLayout.defaultSize)
            window.contentMinSize = DashboardLayout.minimumSize
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.center()
            mainWindow = window
        }
        #if DEBUG
        if navigationFixture {
            mainWindow?.alphaValue = 0
            mainWindow?.ignoresMouseEvents = true
            mainWindow?.orderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            mainWindow?.deminiaturize(nil)
            mainWindow?.makeKeyAndOrderFront(nil)
        }
        #else
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.deminiaturize(nil)
        mainWindow?.makeKeyAndOrderFront(nil)
        #endif
        appState.setRetroMeterVisible(
            MenuBarIconStyle.resolve(defaults: .standard).theme == .retro && !appState.dashboardShowsSettings,
            surface: "window")
    }

    /// Reopening always reveals Dashboard, independently of icon preferences.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        appState?.openDashboard()
        return true
    }

    /// `voicehub://pair?…` (#96): opens Settings → Models with the Add form
    /// filled in from the link. Nothing is sent until the person presses
    /// Connect, so a link on a web page can't add a server by itself.
    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.last(where: { $0.scheme?.lowercased() == "voicehub" }) else { return }
        guard appState != nil else { launchPairingLink = url; return }
        openPairingLink(url)
    }

    /// #101: the `voice-hub` command is on by default. The released app links
    /// its bundled tool as ~/.local/bin/voice-hub at launch, only where that
    /// path is free or already Voice Hub's, never over another program's file,
    /// and not after the user removed it (CommandLineToolLink). Test copies
    /// (`.candidate`, VOICEHUB_APP_SUPPORT_DIR) never touch ~/.local/bin.
    /// Off the main thread; it can never fail the launch.
    private func linkCommandLineTool() {
        guard CommandLineToolLink.linksAtLaunch(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                environment: ProcessInfo.processInfo.environment) else { return }
        let link = CommandLineToolLink.forThisApp()
        let state: VoiceAppState? = appState
        DispatchQueue.global(qos: .utility).async { [weak state] in
            let outcome = link.ensureAtLaunch()
            DispatchQueue.main.async {
                state?.logDiagnostic("Command-line tool \(CommandLineToolLink.displayPath) at launch: \(outcome.logText)")
            }
        }
    }

    private func openPairingLink(_ url: URL) {
        appState.pendingPairingLink = url
        appState.openDashboard(settings: true, page: .models)
    }

    public func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard appState != nil else { return false }
        appState.openDashboard()
        return true
    }

    public func windowWillClose(_ notification: Notification) {
        appState.dashboardShowsSettings = false
        appState.setRetroMeterVisible(false, surface: "window")
    }

    // MARK: - Menu bar icon updates

    private func observeState() {
        appState.$sttState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        appState.$playbackState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIconStyle() }
            .store(in: &cancellables)
    }

    /// Theme and the colour switch live in UserDefaults; switching either one
    /// redraws the icon at once (spec 2026-10-01: the theme switches live).
    private func refreshIconStyle() {
        let style = MenuBarIconStyle.resolve(defaults: .standard)
        guard style != shownIconStyle else { return }
        shownIconStyle = style
        // Both themes' Recording icons follow the live input level (round 4:
        // Standard's wave too), so a shown menu-bar icon always asks for the
        // level meter. It only measures while a recording is actually open.
        appState.setRetroMeterVisible(statusItem.isVisible, surface: "menubar")
        updateIcon()
    }

    private func updateIcon() {
        guard statusItem.button != nil else { return }
        stopAnimation()
        // A hidden menu-bar icon runs no animation timers; applySurfaces
        // redraws it when it comes back.
        guard statusItem.isVisible else { return }

        if shownIconStyle?.theme == .retro {
            startRetroIcon()
            return
        }

        switch appState.sttState {
        case .recording:
            startWaveAnimation()
            return
        case .transcribing:
            startTranscribeAnimation()
            return
        case .idle:
            break
        }

        switch appState.playbackState {
        case .generating:
            startTranscribeAnimation()
        case .playing:
            startSpeakerAnimation()
        case .paused:
            setIcon(VoiceAppDelegate.drawPause())
        case .idle:
            setIcon(VoiceAppDelegate.drawLogo())
        }
    }

    /// Standard: today's Whisper-style set, monochrome template in a square item.
    private func setIcon(_ image: NSImage) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = statusItem.button else { return }
            statusItem.length = NSStatusItem.squareLength
            button.imageScaling = standardImageScaling
            button.image = image
            button.image?.isTemplate = true
            button.contentTintColor = nil
            button.title = ""
        }
    }

    // MARK: - Retro CRT menu-bar icon (v7 pixel mic set)

    private var retroGlyph: MenuBarIcon.Glyph = .idle
    private var retroPhase = 0

    private func startRetroIcon() {
        retroGlyph = MenuBarIcon.glyph(stt: appState.sttState, playback: appState.playbackState)
        retroPhase = 0
        showRetroFrame()
        guard let interval = MenuBarIcon.phaseInterval(retroGlyph) else { return }
        animationTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            retroPhase = (retroPhase + 1) % MenuBarIcon.phaseCount
            showRetroFrame()
        }
    }

    private func showRetroFrame() {
        let style = shownIconStyle ?? MenuBarIconStyle.resolve(defaults: .standard)
        let level: Float? = retroGlyph == .recording ? appState.micLevel : nil
        let sprite = MenuBarIcon.sprite(retroGlyph, phase: retroPhase, level: level)
        let image = MenuBarIcon.image(sprite, treatment: MenuBarIcon.treatment(style))

        // Same main-queue hop as setIcon, so frames from either theme land in order.
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = statusItem.button else { return }
            statusItem.length = NSStatusItem.squareLength
            button.imageScaling = .scaleNone
            button.image = image
            button.contentTintColor = nil
            button.title = ""
        }
    }

    /// Standard's recording wave at `waveLevels` loudness steps (round 4: it
    /// follows the voice), 30 frames each, rendered once.
    static let waveLevels = 5
    private static let cachedWaveFrames: [[NSImage]] = (0..<waveLevels).map {
        prerenderWaveFrames(level: CGFloat($0) / CGFloat(waveLevels - 1))
    }

    static func waveLevelIndex(_ level: Float) -> Int {
        let clamped = max(0, min(1, level.isFinite ? level : 0))
        return Int((clamped * Float(waveLevels - 1)).rounded())
    }
    private static let cachedTranscribeFrames: [NSImage] = prerenderTranscribeFrames()
    private static let cachedSpeakerFrames: [NSImage] = prerenderSpeakerFrames()

    private func startWaveAnimation() {
        animationFrame = 0
        let frames = VoiceAppDelegate.cachedWaveFrames
        setIcon(frames[VoiceAppDelegate.waveLevelIndex(appState.micLevel)][0])
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let level = frames[VoiceAppDelegate.waveLevelIndex(appState.micLevel)]
            animationFrame = (animationFrame + 1) % level.count
            setIcon(level[animationFrame])
        }
    }

    private func startTranscribeAnimation() {
        animationFrame = 0
        animationFrames = VoiceAppDelegate.cachedTranscribeFrames
        setIcon(animationFrames[0])
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            animationFrame = (animationFrame + 1) % animationFrames.count
            setIcon(animationFrames[animationFrame])
        }
    }

    private func startSpeakerAnimation() {
        animationFrame = 0
        animationFrames = VoiceAppDelegate.cachedSpeakerFrames
        setIcon(animationFrames[0])
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            animationFrame = (animationFrame + 1) % animationFrames.count
            setIcon(animationFrames[animationFrame])
        }
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animationFrames = []
    }

    // MARK: - Custom-drawn icons (ported from Open-Wispr, MIT)

    private static let waveBaseHeights: [CGFloat] = [4, 8, 12, 8, 4]
    /// The recording wave is a touch taller than the resting logo (round 4,
    /// owner: "slightly bigger"), still inside the 18pt cell.
    private static let waveRecordingHeights: [CGFloat] = [5, 10, 14, 10, 5]
    /// Share of the full height shown in silence; the rest follows the level.
    private static let waveQuietShare: CGFloat = 0.35
    private static let waveBarWidth: CGFloat = 2.0
    // Five 2pt bars + four 1pt gaps = 14pt, centered with 2pt margins.
    // The former 2.5pt gap overflowed the 18pt image and clipped both edges.
    private static let waveGap: CGFloat = 1
    private static let waveFrameCount = 30
    private static let transcribeFrameCount = 30

    static func drawLogo() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            let centerX = rect.midX
            let centerY = rect.midY
            let totalWidth = CGFloat(waveBaseHeights.count) * waveBarWidth
                + CGFloat(waveBaseHeights.count - 1) * waveGap
            let startX = centerX - totalWidth / 2
            for (i, height) in waveBaseHeights.enumerated() {
                let x = startX + CGFloat(i) * (waveBarWidth + waveGap)
                let y = centerY - height / 2
                let barRect = NSRect(x: x, y: y, width: waveBarWidth, height: height)
                NSGraphicsContext.current?.shouldAntialias = false
                barRect.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// One loop of the recording wave at a live input `level` (0...1).
    static func prerenderWaveFrames(level: CGFloat = 1) -> [NSImage] {
        let count = waveFrameCount
        let envelope = waveQuietShare + (1 - waveQuietShare) * max(0, min(1, level))
        let minScale: CGFloat = 0.3
        let phaseOffsets: [Double] = [0.0, 0.15, 0.3, 0.45, 0.6]
        return (0..<count).map { frame in
            let t = Double(frame) / Double(count)
            let size = NSSize(width: 18, height: 18)
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.black.setFill()
                let centerX = rect.midX
                let centerY = rect.midY
                let totalWidth = CGFloat(waveRecordingHeights.count) * waveBarWidth
                    + CGFloat(waveRecordingHeights.count - 1) * waveGap
                let startX = centerX - totalWidth / 2
                for (i, baseHeight) in waveRecordingHeights.enumerated() {
                    let phase = t - phaseOffsets[i]
                    let scale = minScale
                        + (1.0 - minScale) * CGFloat((sin(phase * 2.0 * .pi) + 1.0) / 2.0)
                    // Even whole-point heights keep both edges on-grid around y=9.
                    let height = max(2, (baseHeight * envelope * scale / 2).rounded() * 2)
                    let x = startX + CGFloat(i) * (waveBarWidth + waveGap)
                    let y = centerY - height / 2
                    let barRect = NSRect(x: x, y: y, width: waveBarWidth, height: height)
                    NSGraphicsContext.current?.shouldAntialias = false
                    barRect.fill()
                }
                return true
            }
            image.isTemplate = true
            return image
        }
    }

    static func prerenderTranscribeFrames() -> [NSImage] {
        let count = transcribeFrameCount
        let maxBounce: CGFloat = 3.0
        return (0..<count).map { frame in
            let t = Double(frame) / Double(count)
            let size = NSSize(width: 18, height: 18)
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.black.setFill()
                let dotSize: CGFloat = 3
                let gap: CGFloat = 3.0
                let centerY = rect.midY - dotSize / 2
                let totalWidth = 3 * dotSize + 2 * gap
                let startX = rect.midX - totalWidth / 2
                for i in 0..<3 {
                    let phase = t - Double(i) * 0.15
                    let bounce = maxBounce * CGFloat(max(0, sin(phase * 2.0 * .pi)))
                    let x = startX + CGFloat(i) * (dotSize + gap)
                    let y = centerY + bounce
                    let dotRect = NSRect(x: x, y: y, width: dotSize, height: dotSize)
                    NSBezierPath(ovalIn: dotRect).fill()
                }
                return true
            }
            image.isTemplate = true
            return image
        }
    }

    private static let speakerFrameCount = 30

    static func prerenderSpeakerFrames() -> [NSImage] {
        let count = speakerFrameCount
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        return (0..<count).map { frame in
            let v = Double(frame) / Double(count)
            let base = NSImage(
                systemSymbolName: "wave.3.right",
                variableValue: v,
                accessibilityDescription: "Playing"
            )
            let image = base?.withSymbolConfiguration(config) ?? NSImage()
            image.isTemplate = true
            return image
        }
    }

    static func drawPause() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            let barWidth: CGFloat = 2.5
            let barHeight: CGFloat = 10
            let gap: CGFloat = 2.0
            let radius: CGFloat = 0.75
            let totalWidth = barWidth * 2 + gap
            let startX = rect.midX - totalWidth / 2
            let y = rect.midY - barHeight / 2

            let bar1 = NSRect(x: startX, y: y, width: barWidth, height: barHeight)
            NSBezierPath(roundedRect: bar1, xRadius: radius, yRadius: radius).fill()
            let bar2 = NSRect(x: startX + barWidth + gap, y: y, width: barWidth, height: barHeight)
            NSBezierPath(roundedRect: bar2, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Popover

    /// When the popover was dismissed by the very mouse-down on our icon
    /// (transient behaviour), the button action that follows must not reopen
    /// it: that close-then-reopen is the "dropped click" (owner, 1.6.53).
    private var lastPopoverClose = Date.distantPast

    @objc private func togglePopover() {
        if !popover.isShown, Date().timeIntervalSince(lastPopoverClose) < 0.25 { return }
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async { [weak self] in
                self?.popover.contentViewController?.view.window?.makeKey()
            }
        }
    }

    private func installEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: NSLocalizedString("Open Voice Hub Window", comment: "menu"),
                        action: #selector(openMainWindow), keyEquivalent: "0")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Quit Voice Hub", comment: "menu"),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: NSLocalizedString("Edit", comment: "menu"))
        editMenu.addItem(withTitle: NSLocalizedString("Undo", comment: "menu"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: NSLocalizedString("Redo", comment: "menu"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: NSLocalizedString("Cut", comment: "menu"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: NSLocalizedString("Copy", comment: "menu"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: NSLocalizedString("Paste", comment: "menu"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: NSLocalizedString("Select All", comment: "menu"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // Window menu — gives the normal-app surface standard Minimize/Close.
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: NSLocalizedString("Window", comment: "menu"))
        windowMenu.addItem(withTitle: NSLocalizedString("Minimize", comment: "menu"),
                           action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: NSLocalizedString("Close", comment: "menu"),
                           action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func dismissPopover() {
        popover.performClose(nil)
    }
}

extension VoiceAppDelegate: NSPopoverDelegate {
    public func popoverDidShow(_ notification: Notification) {
        panelCloser?.panelDidOpen()
    }

    public func popoverDidClose(_ notification: Notification) {
        lastPopoverClose = Date()
        panelCloser?.panelDidClose()
    }
}

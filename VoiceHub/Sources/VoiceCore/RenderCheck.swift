import AppKit
import SwiftUI
import TicToolsTheme

/// Dev-only: render VoicePopover to a PNG so layout can be verified headlessly.
public enum RenderCheck {
    /// The VoiceHub package directory. RenderCheck lives in VoiceCore, which ships in
    /// the release app, and #filePath would bake this machine's absolute source path
    /// into that binary. Release builds use the working directory instead
    /// (`swift run -c release RenderCheck` runs from VoiceHub/).
    private static var packageDirectory: URL {
        #if DEBUG
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #else
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        #endif
    }

    /// Headless render of the Settings pane — the voice picker lives here, and a
    /// grouped picker + audition button is the kind of layout that only a look
    /// can confirm.
    public static func renderSettings(width: CGFloat, theme: String = "standard", to path: String,
                                      height: CGFloat = 900, scroll: CGFloat = 0) {
        let plist = packageDirectory.appendingPathComponent("Info-Voice.plist")
        let version = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String)
        render(AnyView(VoicePopover(hostedInWindow: true, showSettingsInitially: true, previewVersion: version)),
               width: width, height: height, theme: theme, to: path, scroll: scroll)
    }

    public static func renderWindow(width: CGFloat, theme: String = "standard", to path: String, height: CGFloat = 500) {
        let env = ProcessInfo.processInfo.environment
        let recording = env["VOICEHUB_RENDER_WINDOW_RECORDING"] == "1"
        render(AnyView(VoicePopover(hostedInWindow: true, showRecentInitially: env["VOICEHUB_RENDER_RECENT"] == "open")),
               width: width, height: height, theme: theme, recording: recording, level: 0.65, to: path)
    }

    /// The console meter's settled reading for a steady microphone level in
    /// dBFS, through the app's own meter path (`recording retro … -24dB`).
    public static func meterLevel(decibels: Float) -> Float {
        AudioLevel.Meter.settled(db: decibels)
    }

    public static func renderVoicePopover(width: CGFloat, theme: String = "standard", recording: Bool = false,
                                          level: Float = 0, to path: String) {
        // VOICEHUB_RENDER_RECENT=open draws Retro's Recent list open.
        let recentOpen = ProcessInfo.processInfo.environment["VOICEHUB_RENDER_RECENT"] == "open"
        render(AnyView(VoicePopover(showRecentInitially: recentOpen)), width: width, height: 0, theme: theme,
               recording: recording, level: level, to: path)
    }

    /// The menu-bar icon exactly as the app draws it, on mock dark/light bars:
    /// one PNG at real size for `scale` (1:1 device pixels, 24pt bar) and one
    /// nearest-neighbour ×`zoom` copy of those same pixels. Standard rows are
    /// today's Whisper-style set (template); Retro rows are the v7 pixel set,
    /// coloured and template, with Recording at several live input levels.
    public static func renderMenuBar(scale: Int, zoom: Int, to directory: String) {
        typealias Icon = MenuBarIcon
        func retro(_ sprites: [Icon.Sprite], _ t: Icon.Treatment) -> [NSImage] {
            sprites.map { Icon.image($0, treatment: t) }
        }
        let dots = VoiceAppDelegate.prerenderTranscribeFrames()
        // Round 4: Standard's recording wave follows the input level.
        let waves = [0, 0.5, 1].map { VoiceAppDelegate.prerenderWaveFrames(level: $0) }
        let speaker = VoiceAppDelegate.prerenderSpeakerFrames()
        let standard: [(String, [NSImage])] = [
            ("std idle", [VoiceAppDelegate.drawLogo()]),
            ("std rec level 0", [0, 7, 15, 22].map { waves[0][$0] }),
            ("std rec level .5", [0, 7, 15, 22].map { waves[1][$0] }),
            ("std rec level 1", [0, 7, 15, 22].map { waves[2][$0] }),
            ("std working", [0, 7, 15, 22].map { dots[$0] }),
            ("std speaking", [0, 7, 15, 22].map { speaker[$0] }),
            ("std paused", [VoiceAppDelegate.drawPause()]),
        ]
        var rows: [(String, [NSImage])] = []
        for (name, images) in standard { rows.append((name, images)) }
        for t in [Icon.Treatment.coloured, .monochromeTemplate] {
            let tag = t == .coloured ? "colour" : "template"
            rows.append(("retro idle \(tag)", retro([Icon.sprite(.idle)], t)))
            rows.append(("retro rec 0/.4 \(tag)", retro([0, 1, 2, 3].map {
                Icon.sprite(.recording, phase: $0, level: $0 < 2 ? Float(0) : 0.4) }, t)))
            rows.append(("retro rec .7/1 \(tag)", retro([0, 1, 2, 3].map {
                Icon.sprite(.recording, phase: $0, level: $0 < 2 ? Float(0.7) : 1) }, t)))
            rows.append(("retro working \(tag)", retro((0..<Icon.phaseCount).map { Icon.sprite(.working, phase: $0) }, t)))
            let speaking = retro((0..<Icon.phaseCount).map { Icon.sprite(.speaking, phase: $0) }, t)
            rows.append(("retro speaking \(tag)", speaking))
            rows.append(("retro paused \(tag)", retro([Icon.sprite(.paused)], t)))
            // Transparent native-size frames as well as the dark/light review sheet.
            for (phase, image) in speaking.enumerated() {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 18 * scale, pixelsHigh: 18 * scale,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = image.size
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: NSRect(origin: .zero, size: image.size))
                NSGraphicsContext.restoreGraphicsState()
                let path = "\(directory)/retro-speaking-\(tag)-phase\(phase)-\(scale)x.png"
                do {
                    guard let png = rep.representation(using: .png, properties: [:]) else { continue }
                    try png.write(to: URL(fileURLWithPath: path))
                    print("wrote \(path)")
                } catch { print("render failed: \(error)") }
            }
        }
        let gap = 8, barHeight = 24, label = 120
        let rowWidth = rows.map { $0.1.reduce(0) { $0 + Int($1.size.width) + gap } }.max()! + label
        let width = rowWidth, height = rows.count * 2 * (barHeight + 2)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        ctx.imageInterpolation = .none
        NSGraphicsContext.current = ctx
        NSColor(white: 0.35, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        var top = height
        for (name, images) in rows {
            for dark in [true, false] {
                top -= barHeight + 2
                (dark ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.92, alpha: 1)).setFill()
                NSRect(x: 0, y: top, width: width, height: barHeight).fill()
                let fg = dark ? NSColor.white : NSColor.black
                (name as NSString).draw(at: NSPoint(x: 3, y: top + 6), withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 7, weight: .regular),
                    .foregroundColor: fg.withAlphaComponent(0.6)])
                var x = label
                for source in images {
                    var image = source
                    if image.isTemplate {
                        // What macOS does to a template item: tint to the bar's ink.
                        image = NSImage(size: source.size, flipped: false) { r in
                            source.draw(in: r); fg.set(); r.fill(using: .sourceAtop); return true
                        }
                    }
                    let w = Int(source.size.width), h = Int(source.size.height)
                    image.draw(in: NSRect(x: x, y: top + (barHeight - h) / 2, width: w, height: h))
                    x += w + gap
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let real = "\(directory)/menubar-real-\(scale)x.png"
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: real))
        print("wrote \(real)")
        guard zoom > 1, let cg = rep.cgImage,
              let big = CGContext(data: nil, width: cg.width * zoom, height: cg.height * zoom, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        big.interpolationQuality = .none
        big.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width * zoom, height: cg.height * zoom))
        let zoomed = "\(directory)/menubar-real-\(scale)x-zoom\(zoom).png"
        if let out = big.makeImage() {
            try? NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: zoomed))
            print("wrote \(zoomed)")
        }
    }

    /// The Retro wordmark alone, under the Retro root (so the root's font
    /// design is in play), rendered natively at `scale` by ImageRenderer.
    @MainActor
    public static func renderWordmark(scale: CGFloat, to path: String) {
        let view = TicToolsWordmark(brand: .app).padding(12)
            .themeRoot(brand: .app, theme: .retro, allowsSweep: false)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cg = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)  (\(cg.width)x\(cg.height))")
    }

    private static func render(_ view: AnyView, width: CGFloat, height: CGFloat,
                               theme: String, recording: Bool = false, level: Float = 0, to path: String,
                               scroll: CGFloat = 0) {
        let icon = packageDirectory.appendingPathComponent("Resources/VoiceHub.icns")
        if let image = NSImage(contentsOf: icon) { NSApp.applicationIconImage = image }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        let isolated = env["VOICEHUB_RENDER_FIXTURE_ONLY"] == "1"
        VoiceAppState.navigationFixtureConstruction = isolated
        let state = VoiceAppState()
        VoiceAppState.navigationFixtureConstruction = false
        // Recording renders in both themes (the STT card's Recording badge).
        if isolated || (env["VOICEHUB_RENDER_MODELS"] != "none" && (theme == "retro" || recording)) {
            state.configureRenderFixture(recording: recording, level: level)
        }
        state.configureRenderEnvironmentFixture(env)
        if isolated && recording { state.configureRenderFixture(recording: true, level: level) }
        state.settingsPage = VoiceSettingsPage(rawValue: env["VOICEHUB_RENDER_SETTINGS_PAGE"] ?? "") ?? .display
        #else
        let state = VoiceAppState()
        #endif
        // Isolate AppStorage too: render checks must not alter the installed app's
        // chosen theme, and both themes must be reproducible in one invocation.
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.RenderCheck")
        defer { ThrowawayDefaults.remove(suite) }
        defaults.set(theme, forKey: "visualTheme")
        #if DEBUG
        if isolated { defaults.set(false, forKey: ThemePreferences.sweepDefaultsKey) }
        #endif
        // VOICEHUB_RENDER_SCALE=2 renders at Retina density (pixel-art checks).
        let scale = Int(ProcessInfo.processInfo.environment["VOICEHUB_RENDER_SCALE"] ?? "") ?? 1
        // Paint the window background behind the view: the app's text follows the
        // system (often dark) appearance, and on a transparent bitmap it renders
        // white-on-white and looks missing. A window-less hosting view reports
        // display scale 1; a Retina render tells the views the truth, since the
        // Retro title snaps to whole points against the device-pixel grid.
        let host = NSHostingView(rootView: view
            .environmentObject(state)
            .defaultAppStorage(defaults)
            .environment(\.displayScale, CGFloat(max(scale, 1)))
            .environment(\.settingsRenderScrollOffset, scroll)
            .environment(\.consoleBlinkFrozen, true)
            .background(Color(nsColor: .windowBackgroundColor)))
        // A window-less host ignores the Retro root's preferredColorScheme(.dark),
        // which the app's popover/window honour; give Retro the dark appearance
        // it gets on screen (otherwise its text renders in light-mode black).
        if theme == "retro" { host.appearance = NSAppearance(named: .darkAqua) }
        host.frame = NSRect(x: 0, y: 0, width: width, height: height > 0 ? height : 900)
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI settle one runloop tick so the hosting view fully lays out.
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        if height == 0 {
            // The real NSPopover uses preferredContentSize. A fixed English
            // fixture height cropped French headers/footers; fit settled content.
            for _ in 0..<3 {
                host.setFrameSize(NSSize(width: width, height: ceil(max(1, host.fittingSize.height))))
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
        }
        guard let rep = scale > 1
            ? NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale,
                               pixelsHigh: Int(host.bounds.height) * scale, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            : host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            do {
                let output = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: output)
            } catch { preconditionFailure("PNG write failed: \(error)") }
            print("wrote \(path)  (\(Int(host.bounds.width))x\(Int(host.bounds.height)))")
        }
    }
}

// MARK: - Settings open timing (dev-only)

/// Records how long the main run loop stays busy between waits. Any single busy
/// stretch over ~16 ms is a dropped frame.
private final class MainThreadBusyMeter {
    private(set) var stretches: [Double] = []
    private var started: CFAbsoluteTime?
    private var observer: CFRunLoopObserver?

    func start() {
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting {
                started = now
            } else if let begin = started {
                stretches.append((now - begin) * 1000)
                started = nil
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func reset() { stretches = []; started = CFAbsoluteTimeGetCurrent() }

    func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }
}

extension RenderCheck {
    /// `swift run RenderCheck perf [theme] [rounds]`: hosts the desktop view
    /// in an invisible NSPopover + NSHostingController, clicks its gear
    /// `rounds` times, and prints how long the main thread stayed busy while
    /// Settings opened, plus the cost of the individual reads the pane makes.
    /// This is a fixture interaction check, not a native-window lifecycle test.
    /// The app-support folder is RenderCheck's isolated scratch folder.
    @MainActor
    public static func perfSettings(theme: String, rounds: Int) {
        let state = VoiceAppState()
        let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.RenderCheck")
        defer { ThrowawayDefaults.remove(suite) }
        defaults.set(theme, forKey: "visualTheme")
        // Exercise the desktop Settings owner in an invisible host. The real
        // menu-bar view intentionally never renders Settings any more.
        let host = NSHostingController(rootView: AnyView(VoicePopover(hostedInWindow: true)
            .frame(width: DashboardLayout.defaultSize.width, height: DashboardLayout.defaultSize.height)
            .environmentObject(state)
            .defaultAppStorage(defaults)))
        host.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.contentSize = DashboardLayout.defaultSize
        popover.animates = true
        popover.contentViewController = host
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = NSWindow(contentRect: NSRect(x: screen.midX - 10, y: screen.maxY - 10, width: 20, height: 10),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        anchor.alphaValue = 0
        anchor.orderFrontRegardless()
        func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        popover.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
        host.view.window?.alphaValue = 0   // laid out and drawn, but invisible on screen
        spin(1.0)

        /// Click the header's gear/back button (top-right of the popover).
        func clickGear() {
            guard let window = host.view.window else { return }
            let frame = host.view.convert(host.view.bounds, to: nil)
            let point = NSPoint(x: frame.maxX - 16 - 14, y: frame.maxY - 12 - 14)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
            }
        }

        let meter = MainThreadBusyMeter()
        meter.start()
        print("theme=\(theme) appSupport=\(Paths.appSupportDir)")
        // Showing the popover must stay cheap too (a fix must not just move the work).
        var shows: [Double] = []
        let showRounds = ProcessInfo.processInfo.environment["VOICEHUB_PERF_SKIP_SHOW"] == nil ? rounds : 1
        for _ in 1...showRounds {
            popover.close()
            spin(0.5)
            meter.reset()
            popover.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
            host.view.window?.alphaValue = 0
            spin(0.8)
            shows.append(meter.stretches.max() ?? 0)
            print("popover show stretches (ms, in order): " + meter.stretches.filter { $0 > 2 }
                .map { String(format: "%.1f", $0) }.joined(separator: " "))
        }
        shows.sort()
        print(String(format: "popover show: longest stretch median %.1f ms, max %.1f ms",
                     shows[shows.count / 2], shows.last ?? 0))
        var worst: [Double] = []
        var backs: [Double] = []
        for round in 1...rounds {
            let closedHeight = host.view.frame.height
            meter.reset()
            clickGear()                      // open desktop Settings
            spin(1.0)
            precondition(state.dashboardShowsSettings, "Gear did not open desktop Settings")
            let busy = meter.stretches
            let openHeight = host.view.frame.height
            meter.reset()
            clickGear()                      // same gear returns to Dashboard
            spin(0.8)
            precondition(!state.dashboardShowsSettings, "Gear did not return to Dashboard")
            backs.append(meter.stretches.max() ?? 0)
            let longest = busy.max() ?? 0
            worst.append(longest)
            print("  stretches (ms, in order): " + busy.filter { $0 > 2 }
                .map { String(format: "%.1f", $0) }.joined(separator: " "))
            print(String(format: "open %d: longest main-thread stretch %6.1f ms, stretches >16 ms: %d, total busy %6.1f ms  (height %.0f -> %.0f)",
                         round, longest, busy.filter { $0 > 16 }.count, busy.reduce(0, +),
                         closedHeight, openHeight))
        }
        meter.stop()
        worst.sort()
        print(String(format: "longest stretch per open: median %.1f ms, max %.1f ms",
                     worst[worst.count / 2], worst.last ?? 0))
        backs.sort()
        print(String(format: "back to main view: longest stretch median %.1f ms, max %.1f ms",
                     backs[backs.count / 2], backs.last ?? 0))

        func time(_ label: String, repeats: Int = 5, _ work: () -> Void) {
            var samples: [Double] = []
            for _ in 0..<repeats {
                let t = CFAbsoluteTimeGetCurrent(); work(); samples.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            samples.sort()
            print(String(format: "  %-40@ median %7.2f ms  max %7.2f ms", label as NSString,
                         samples[samples.count / 2], samples.last ?? 0))
        }
        print("individual reads:")
        time("AppStorageUsage.bytes(appSupport)") { _ = AppStorageUsage.bytes(at: URL(fileURLWithPath: Paths.appSupportDir)) }
        time("ServerAccessLog.count()") { _ = ServerAccessLog.shared.count() }
        time("Services.availableInputDevices()") { _ = Services.availableInputDevices() }
        time("Services.availableOutputDevices()") { _ = Services.availableOutputDevices() }
        popover.close()
        anchor.orderOut(nil)
    }
}

extension RenderCheck {
    /// `swift run RenderCheck piper <out.wav> [text]`: synthesize through the
    /// app's own Piper path (`Services.synthesizePiperWav`, the one Speak and the
    /// Settings preview use) with the first installed voice. Dev check only.
    public static func synthesizePiper(text: String, to path: String) -> Bool {
        guard let voice = Services.availablePiperVoices().first else {
            print("no Piper voice installed in \(Paths.piperVoicesDir)"); return false
        }
        print("voice=\(voice) python=\(Services.piperPython() ?? "none") available=\(ModelCatalog.piperAvailable())")
        guard let wav = Services.synthesizePiperWav(text: text, voice: voice) else { return false }
        try? wav.write(to: URL(fileURLWithPath: path))
        print("wrote \(path) (\(wav.count) bytes)")
        return true
    }
}

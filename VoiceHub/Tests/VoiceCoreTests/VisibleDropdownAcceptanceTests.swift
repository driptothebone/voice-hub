import AppKit
import SwiftUI
import TicToolsTheme
import XCTest

// Opt-in visible QA only: real app views, synthetic state, no installed app.
// Local NSApp mouse events deliberately avoid AXPress (which opens the hidden
// native accessibility picker instead of the visible CRT child panel).
@MainActor private enum VisibleDropdownQA {
    static var output: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["CRT_DROPDOWN_UI_DIR"]!) }
    static func settle(_ seconds: Double = 0.25) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static func log(_ text: String) { print("VISIBLE_QA pid=\(getpid()) \(text)"); fflush(stdout) }
    static func anchors(_ view: NSView) -> [NSView] {
        (String(describing: type(of: view)) == "Anchor" ? [view] : []) + view.subviews.flatMap(anchors)
    }
    static func click(_ point: NSPoint, in window: NSWindow) {
        log("NSApp mouseDown+mouseUp window=\(window.windowNumber) point=\(point)")
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        settle()
    }
    static func open(_ anchor: NSView, in window: NSWindow) {
        click(anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil), in: window)
    }
    static func key(_ code: UInt16, in window: NSWindow) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: code == 53 ? "\u{1b}" : code == 36 ? "\r" : "\u{f701}",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        settle(0.08)
    }
    static func window<V: View>(_ view: V, title: String, size: NSSize, retro: Bool) -> NSWindow {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        if !NSApp.isRunning { NSApp.finishLaunching() }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = title + " — ISOLATED QA FIXTURE"
        w.appearance = NSAppearance(named: retro ? .darkAqua : .aqua)
        w.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        w.center(); NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil)
        settle(0.9)
        log("WINDOW number=\(w.windowNumber) active=\(NSApp.isActive) key=\(w.isKeyWindow) frame=\(w.frame)")
        return w
    }
    static func ax(_ root: Any, depth: Int = 0) -> [[String: String]] {
        guard depth < 35, let node = root as? NSObject else { return [] }
        func value(_ key: String) -> Any? {
            node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
        }
        var result = [["role": value("accessibilityRole") as? String ?? "",
                       "label": value("accessibilityLabel") as? String ?? value("accessibilityTitle") as? String ?? "",
                       "value": String(describing: value("accessibilityValue") ?? ""),
                       "frame": NSStringFromRect((value("accessibilityFrame") as? NSValue)?.rectValue ?? .zero)]]
        for child in value("accessibilityChildren") as? [Any] ?? [] { result += ax(child, depth: depth + 1) }
        return result
    }
    static func saveAX(_ window: NSWindow, name: String, label: String) throws {
        let nodes = ax(window)
        try JSONSerialization.data(withJSONObject: nodes, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(name + "-ax.json"))
        log("AX label=\(label) nodes=\(nodes.count) matches=\(nodes.filter { $0["label"] == label })")
        // In-process NSAccessibility traversal omits SwiftUI virtual children.
        // An external AX client must establish this gate; do not infer failure
        // or success from this diagnostic tree (even for an active app host).
        log("EXTERNAL_AX_REQUIRED label=\(label) active=\(NSApp.isActive) key=\(window.isKeyWindow)")
    }
    static func screenshot(_ window: NSWindow, name: String) throws {
        // A separate .app QA host has no Screen Recording grant. The approved
        // external driver captures it; never request/bypass permission here.
        if ProcessInfo.processInfo.environment["CRT_DROPDOWN_EXTERNAL_CAPTURE"] == "1" {
            log("EXTERNAL_SCREENSHOT_REQUIRED name=\(name) window=\(window.windowNumber)"); return
        }
        // Screen composition, not cacheDisplay: includes detached popup borders.
        var rect = window.frame
        for child in window.childWindows ?? [] where child.isVisible { rect = rect.union(child.frame) }
        rect = rect.insetBy(dx: -4, dy: -4)
        let screenTop = NSScreen.screens.first!.frame.maxY
        let region = "\(Int(rect.minX)),\(Int(screenTop - rect.maxY)),\(Int(rect.width)),\(Int(rect.height))"
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-R" + region, output.appendingPathComponent(name + ".png").path]
        try task.run(); task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0, "Candidate-only composited screenshot")
        log("SCREENSHOT \(name) region=\(region) children=\(window.childWindows?.count ?? 0)")
    }
    static func popup(_ window: NSWindow) throws -> NSWindow {
        XCTAssertEqual(window.childWindows?.count, 1, "Pointer opened visual CRT child panel")
        let panel = try XCTUnwrap(window.childWindows?.first)
        XCTAssertTrue(panel.isVisible && panel.alphaValue == 1)
        XCTAssertTrue(window.frame.contains(panel.frame), "All popup edges bounded by real app window")
        log("POPUP frame=\(panel.frame) owner=\(window.frame)")
        return panel
    }
}

@testable import VoiceCore

@MainActor final class VisibleDropdownAcceptanceTests: XCTestCase {
    func testRealSettingsVoiceDropdown() throws {
        guard let dir = ProcessInfo.processInfo.environment["CRT_DROPDOWN_UI_DIR"] else { throw XCTSkip("Opt-in visible isolated UI QA") }
        let root = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let isolated = root.appendingPathComponent("isolated-state")
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)
        setenv("VOICEHUB_APP_SUPPORT_DIR", isolated.path, 1)
        setenv("VOICEHUB_DIAGNOSTIC_LOG", isolated.appendingPathComponent("diagnostic.log").path, 1)
        setenv("VOICEHUB_MODELS_ROOT", isolated.appendingPathComponent("Models").path, 1)
        setenv("VOICEHUB_KOKORO_MODEL", isolated.appendingPathComponent("missing.onnx").path, 1)
        setenv("VOICEHUB_KOKORO_VOICES", isolated.appendingPathComponent("missing.bin").path, 1)
        setenv("VOICEHUB_SERVER_ENABLED", "0", 1)
        let state = VoiceAppState()
        state.settingsPage = .textToSpeech
        XCTAssertFalse(state.serverEnabled)
        let choices = state.kokoroVoiceGroups.flatMap(\.voices)
        state.ttsVoice = try XCTUnwrap(choices.first?.name)
        let initial = state.ttsVoice
        let pointerChoice = try XCTUnwrap(state.kokoroVoiceGroups.first?.voices.dropFirst().first?.name)
        let last = try XCTUnwrap(state.kokoroVoiceGroups.last?.voices.last?.name)
        for theme in [VisualTheme.retro, .standard] {
            let (defaults, suite) = ThrowawayDefaults.make("VoiceHub.VisibleQA")
            defer { ThrowawayDefaults.remove(suite) }
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            let window = VisibleDropdownQA.window(VoicePopover(hostedInWindow: true, showSettingsInitially: true)
                .environmentObject(state).defaultAppStorage(defaults), title: "Voice Hub \(theme.rawValue)",
                size: NSSize(width: 760, height: 560), retro: theme.isRetro)
            defer { window.close() }
            try VisibleDropdownQA.saveAX(window, name: theme.rawValue, label: "Voice")
            try VisibleDropdownQA.screenshot(window, name: theme.rawValue + "-settings-closed")
            guard theme.isRetro else {
                    VisibleDropdownQA.settle(min(60, Double(ProcessInfo.processInfo.environment["CRT_DROPDOWN_STANDARD_HOLD"] ?? "0") ?? 0))
                    continue
                }
            let orderedAnchors = VisibleDropdownQA.anchors(window.contentView!).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
            XCTAssertTrue(orderedAnchors.count == 2 || orderedAnchors.count == 3)
            let anchor = orderedAnchors[orderedAnchors.count == 3 ? 1 : 0]
            VisibleDropdownQA.log("ANCHORS \(VisibleDropdownQA.anchors(window.contentView!).map { $0.convert($0.bounds, to: nil) })")
            VisibleDropdownQA.open(anchor, in: window)
            let panel = try VisibleDropdownQA.popup(window)
            try VisibleDropdownQA.screenshot(window, name: "retro-pointer-open-full-borders")
            // Hold only when requested, finite <= 30 sec, for external AX capture.
            VisibleDropdownQA.settle(min(30, Double(ProcessInfo.processInfo.environment["CRT_DROPDOWN_UI_HOLD"] ?? "0") ?? 0))
            let scroll = try XCTUnwrap(panel.contentView as? NSScrollView)
            XCTAssertTrue(scroll.documentView!.frame.height > scroll.bounds.height, "Actual voice catalog overflows and scrolls")
            // First heading is inert; first choice is a real pointer selection.
            VisibleDropdownQA.click(NSPoint(x: 35, y: panel.frame.height - 14), in: panel)
            XCTAssertEqual(state.ttsVoice, initial)
            XCTAssertEqual(window.childWindows?.count, 1)
            VisibleDropdownQA.click(NSPoint(x: 35, y: panel.frame.height - 64), in: panel)
            XCTAssertEqual(state.ttsVoice, pointerChoice, "Pointer writes second actual catalog voice")
            XCTAssertTrue(window.childWindows?.isEmpty ?? true)
            VisibleDropdownQA.log("POINTER_SELECTED voice=\(state.ttsVoice)")
            VisibleDropdownQA.open(anchor, in: window)
            for _ in 0...choices.count { VisibleDropdownQA.key(125, in: window) }
            try VisibleDropdownQA.screenshot(window, name: "retro-last-row-visible")
            VisibleDropdownQA.key(36, in: window)
            XCTAssertEqual(state.ttsVoice, last, "Last real catalog voice selected into isolated app state")
            XCTAssertTrue(window.childWindows?.isEmpty ?? true)
            VisibleDropdownQA.log("KEYBOARD_SELECTED last=\(state.ttsVoice)")
            VisibleDropdownQA.open(anchor, in: window)
            VisibleDropdownQA.key(53, in: window)
            XCTAssertTrue(window.childWindows?.isEmpty ?? true, "Escape closes real settings menu")
            VisibleDropdownQA.open(anchor, in: window)
            VisibleDropdownQA.click(NSPoint(x: 12, y: 12), in: window)
            XCTAssertTrue(window.childWindows?.isEmpty ?? true, "Outside pointer closes real settings menu")
            try VisibleDropdownQA.screenshot(window, name: "retro-dismissed")
            window.close()
        }
        VisibleDropdownQA.log("NORMAL_FIXTURE_EXIT VoiceHub no installed product launched")
    }
}

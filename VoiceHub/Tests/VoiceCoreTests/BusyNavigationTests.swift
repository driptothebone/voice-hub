import AppKit
import CryptoKit
import XCTest
@testable import VoiceCore

/// Real state -> real delegate -> real retained NSWindow/VoicePopover content.
/// Source-only fixture: startup and activation are suppressed, windows alpha0.
/// Display-only busy flags deliberately do NOT reproduce capture contention,
/// transcription workers, actual pointer/popover interaction or laptop timing.
final class BusyNavigationTests: XCTestCase {
    private func capturePNG(_ bitmap: NSBitmapImageRep, theme: String) throws -> Data {
        guard theme == "standard" else {
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        // Native materials can leave transparent pixels in cacheDisplay.
        // Composite this Aqua fixture over white, never reconstruct content.
        let context = try XCTUnwrap(CGContext(data: nil, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let rect = CGRect(x: 0, y: 0, width: CGFloat(bitmap.pixelsWide), height: CGFloat(bitmap.pixelsHigh))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.draw(try XCTUnwrap(bitmap.cgImage), in: rect)
        let opaque = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(opaque.representation(using: .png, properties: [:]))
    }

    @MainActor
    func testFirstAndRetainedWindowNavigationAcrossDisplayOnlyBusyStates() throws {
        let env = ProcessInfo.processInfo.environment
        guard let rawRoot = env["VOICEHUB_NAVIGATION_FIXTURE_ROOT"] else {
            throw XCTSkip("Run with scripts/check-busy-navigation.py; never use live state")
        }
        let root = URL(fileURLWithPath: rawRoot).standardizedFileURL.path
        // Symlink-resolved on both sides: the script passes a resolved root
        // (/private/var/...) while Paths.home can report /var/... (#71).
        for path in [Paths.home, Paths.appSupportDir, Paths.modelsRoot, APIKeyStore.defaultURL.path] {
            guard FixturePathIsolation.isInside(path, root: root) else {
                XCTFail("Fixture path is not isolated; no state will be constructed")
                return
            }
        }
        guard env["VOICEHUB_SERVER_TOKEN"] == nil else {
            XCTFail("Inherited API override must be absent"); return
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var rows: [[String: Any]] = []
        for theme in ["standard", "retro"] {
            // Calibrate this isolated test application's native appearance;
            // otherwise cacheDisplay can mix label colours with incompatible
            // material fallbacks. No macOS/user appearance setting is changed.
            NSApp.appearance = NSAppearance(named: theme == "standard" ? .aqua : .darkAqua)
            UserDefaults.standard.setVolatileDomain(["visualTheme": theme, "crtSweepEnabled": false], forName: UserDefaults.argumentDomain)
            for mode in ["idle", "recording", "transcribing"] {
                for firstSettings in [false, true] {
                    VoiceAppState.navigationFixtureConstruction = true
                    let state = VoiceAppState()
                    VoiceAppState.navigationFixtureConstruction = false
                    state.configureRenderFixture(recording: mode == "recording", level: 0.1)
                    state.debugSimulatedRecording = mode == "recording"
                    if mode == "transcribing" { state.sttState = .transcribing }
                    let delegate = VoiceAppDelegate()
                    delegate.prepareNavigationFixture(state: state)
                    defer { delegate.closeNavigationFixture() }
                    var previousWindow: NSWindow?
                    var firstPixels: Data?
                    for (index, settings) in [firstSettings, !firstSettings].enumerated() {
                        previousWindow?.orderOut(nil)
                        let start = ProcessInfo.processInfo.systemUptime
                        var callbackSeconds: Double?
                        DispatchQueue.main.async { callbackSeconds = ProcessInfo.processInfo.systemUptime - start }
                        state.openDashboard(settings: settings, page: settings ? .display : nil)
                        let actionSeconds = ProcessInfo.processInfo.systemUptime - start
                        let window = try XCTUnwrap(delegate.navigationFixtureWindow)
                        let view = try XCTUnwrap(window.contentView)
                        view.layoutSubtreeIfNeeded()
                        let deadline = Date().addingTimeInterval(1)
                        while callbackSeconds == nil && Date() < deadline {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                        }
                        // Settle real SwiftUI publication/layout without waiting on audio.
                        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                        view.layoutSubtreeIfNeeded()
                        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        let bytes = try XCTUnwrap(bitmap.bitmapData)
                        var pixels = Data()
                        for row in 0..<bitmap.pixelsHigh {
                            pixels.append(bytes.advanced(by: row * bitmap.bytesPerRow),
                                          count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
                        }
                        let reused = previousWindow.map { $0 === window } ?? false
                        let changedPagePixels = firstPixels.map { $0 != pixels }
                        XCTAssertTrue(window.isVisible, "actual fixture window must be ordered visible")
                        XCTAssertEqual(window.alphaValue, 0, "fixture must stay invisible to the owner")
                        XCTAssertTrue(window.ignoresMouseEvents)
                        XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
                        XCTAssertGreaterThan(view.bounds.width, 100)
                        XCTAssertGreaterThan(view.bounds.height, 100)
                        XCTAssertGreaterThan(Set(pixels).count, 4, "native content must not be a blank buffer")
                        XCTAssertEqual(state.dashboardShowsSettings, settings)
                        if index > 0 {
                            XCTAssertTrue(reused, "navigation must retain the same actual window")
                            XCTAssertEqual(changedPagePixels, true, "actual page content must change, not just the state flag")
                        }
                        let budget = index == 0 ? 1.5 : 1.0
                        XCTAssertLessThan(actionSeconds, budget)
                        XCTAssertLessThan(callbackSeconds ?? 99, budget)
                        let target = settings ? "settings" : "dashboard"
                        let filename = "\(theme)-\(mode)-first-\(firstSettings ? "settings" : "dashboard")-\(index)-\(target).png"
                        try capturePNG(bitmap, theme: theme)
                            .write(to: URL(fileURLWithPath: root).appendingPathComponent(filename))
                        rows.append(["theme": theme, "display_only_mode": mode, "first_target_settings": firstSettings,
                                     "route": target, "first_window": index == 0, "window_reused": reused,
                                     "visible_alpha_zero": window.isVisible && window.alphaValue == 0,
                                     "action_seconds": actionSeconds, "main_callback_seconds": callbackSeconds ?? -1,
                                     "different_page_pixels": changedPagePixels.map { $0 as Any } ?? NSNull(),
                                     "pixel_sha256": SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined(),
                                     "capture": filename])
                        firstPixels = pixels
                        previousWindow = window
                    }
                    delegate.closeNavigationFixture()
                }
            }
        }
        let report: [String: Any] = ["scope": "real delegate/window/content with suppressed activation, alpha-zero windows, display-only states; not real popover/pointer or capture/worker incident",
                                     "rows": rows]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: root).appendingPathComponent("navigation.json"))
    }
}

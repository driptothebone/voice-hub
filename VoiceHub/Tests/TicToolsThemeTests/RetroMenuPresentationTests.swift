import AppKit
import SwiftUI
import XCTest
@testable import TicToolsTheme

/// Real AppKit sheet/ScrollView fixture, alpha-zero and never activated. No app
/// defaults, keys, network, global input or owner's window is touched.
@MainActor
final class RetroMenuPresentationTests: XCTestCase {
    final class Model: ObservableObject {
        @Published var selection = 0
        @Published var open: String?
        @Published var theme = VisualTheme.retro
        @Published var enabled = true
        @Published var pickerAtTop = false
        @Published var manyOptions = false
        @Published var secondPicker = false
        @Published var actionFrame = CGRect.zero
    }

    struct Fixture: View {
        @ObservedObject var model: Model
        let scroll: Bool
        var picker: some View {
            ThemedMenuPicker("Expiry", selection: $model.selection,
                             options: model.manyOptions ? (0..<40).map { ($0, "Option \($0)") }
                                : [(0, "Never"), (1, "One hour"), (2, "One day"), (3, "One week")],
                             openMenu: $model.open)
                .disabled(!model.enabled)
        }
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Synthetic access-key sheet").font(.headline)
                if !model.pickerAtTop { Spacer() }
                if scroll {
                    ScrollView { VStack { Text("Clipped settings row"); picker } }
                        .frame(height: 64).clipped()
                } else { picker }
                if model.secondPicker {
                    ThemedMenuPicker("Other", selection: $model.selection,
                                     options: [(0, "Never"), (1, "One hour")], openMenu: $model.open)
                }
                HStack {
                    Button("Cancel") {}.buttonStyle(.themed)
                    Spacer()
                    Button("Generate (fixture only)") {}.buttonStyle(.themedProminent)
                }
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { model.actionFrame = proxy.frame(in: .global) }
                        .onChange(of: proxy.frame(in: .global)) { _, frame in model.actionFrame = frame }
                })
                if model.pickerAtTop { Spacer() }
            }
            .padding(16).frame(width: 420, height: 260)
            .themeRoot(brand: .visualizer, theme: model.theme, crtSweepEnabled: false)
        }
    }

    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    /// Settles, then keeps running the main loop (up to 3 s) until `condition` holds.
    func settle(until condition: () -> Bool) {
        settle()
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func accessibilityNodes(_ value: Any, depth: Int = 0) -> [any NSAccessibilityProtocol] {
        guard depth < 20, let node = value as? any NSAccessibilityProtocol else { return [] }
        return [node] + (node.accessibilityChildren() ?? []).flatMap { accessibilityNodes($0, depth: depth + 1) }
    }

    func offscreenAccessibilityNodes(_ host: NSView, sheet: NSWindow) -> [any NSAccessibilityProtocol] {
        let frame = sheet.frame
        let parent = sheet.sheetParent!
        let parentFrame = parent.frame
        parent.setFrameOrigin(NSPoint(x: -12000, y: -12000))
        sheet.setFrameOrigin(NSPoint(x: -12000, y: -12000))
        parent.alphaValue = 1
        sheet.alphaValue = 1
        settle()
        let nodes = accessibilityNodes(host)
        print("NATIVE AX roles=\(nodes.map { String(describing: $0.accessibilityRole()) })")
        parent.alphaValue = 0
        sheet.alphaValue = 0
        parent.setFrame(parentFrame, display: false)
        sheet.setFrame(frame, display: false)
        settle()
        return nodes
    }

    func testSingleOpenAndThemeDismissal() throws {
        try withSheet(scroll: false) { model, sheet, _ in
            model.secondPicker = true
            settle()

            model.open = "Expiry"
            settle()
            XCTAssertEqual(sheet.childWindows?.count, 1)
            model.open = "Other"
            settle()
            XCTAssertEqual(sheet.childWindows?.count, 1, "shared binding replaces rather than stacks menus")
            key(125, characters: "\u{f701}", in: sheet)
            key(126, characters: "\u{f700}", in: sheet)
            key(49, characters: " ", in: sheet)
            XCTAssertEqual(model.selection, 0, "Up and Space must work too")
            model.secondPicker = false
            model.open = "Expiry"
            settle()
            model.theme = .standard
            settle()

            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
        }
    }

    /// AppKit pulls titled windows back onto a display; fixtures must stay off all of them.
    final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    func withSheet(scroll: Bool, _ check: (Model, NSWindow, NSHostingView<Fixture>) throws -> Void) rethrows {
        // AppKit hides alpha-zero windows from AX; the AX helper uses only
        // offscreen, menu-closed fixture windows and never activates them.
        _ = NSApplication.shared

        let model = Model()
        let parent = OffscreenWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 360),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = OffscreenWindow(contentRect: NSRect(x: 100, y: 100, width: 420, height: 260),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        parent.alphaValue = 0
        sheet.alphaValue = 0
        let host = NSHostingView(rootView: Fixture(model: model, scroll: scroll))
        sheet.contentView = host
        parent.orderFront(nil) // No makeKey/activation; every fixture window is invisible.
        parent.beginSheet(sheet)
        // Off every display (#124): the real pointer resting where the menu opens
        // hovered a row and moved the keyboard highlight. Off-screen, no cursor or
        // display layout can reach the fixture, so results depend on the test only.
        parent.setFrameOrigin(NSPoint(x: -12000, y: -12000))
        sheet.setFrameOrigin(NSPoint(x: -12000 + 30, y: -12000 + 66))
        settle()
        XCTAssertNil(parent.screen, "fixture must be off every display")
        XCTAssertNil(sheet.screen, "fixture must be off every display")
        defer { model.open = nil; settle(); parent.endSheet(sheet); sheet.orderOut(nil); parent.orderOut(nil) }
        try check(model, sheet, host)
    }

    func key(_ code: UInt16, characters: String, in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                    context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                    isARepeat: false, keyCode: code)!
        NSApp.sendEvent(event)
        settle()
    }

    func click(_ point: NSPoint, in window: NSWindow) {
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        settle()
    }

    func testMouseOptionsAboveSiblingActionButtonsAndOutsideDismissal() throws {
        try withSheet(scroll: false) { model, sheet, host in
            model.pickerAtTop = true
            model.selection = 1
            settle()
            model.open = "Expiry"
            settle()
            let menu = try XCTUnwrap(sheet.childWindows?.first)
            let rowOne = NSPoint(x: 35, y: menu.frame.height - 3 - 24 * 0.5)
            let screenPoint = menu.convertPoint(toScreen: rowOne)
            let actionInScreen = sheet.convertToScreen(host.convert(model.actionFrame, to: nil))
            XCTAssertTrue(actionInScreen.intersects(menu.frame), "menu must cover the actual sibling action-button row")
            XCTAssertTrue(actionInScreen.contains(screenPoint), "click must be in the would-be Cancel button zone")
            XCTAssertNotNil(menu.contentView?.hitTest(rowOne))
            click(rowOne, in: menu)
            XCTAssertEqual(model.selection, 0, "click must reach the actual detached option, not Cancel")
            XCTAssertNil(model.open)
            model.open = "Expiry"
            settle()
            click(NSPoint(x: 380, y: 15), in: sheet)
            XCTAssertNil(model.open, "outside click dismisses, even when opened by a shared binding")
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
            print("NATIVE pointer menu=\(menu.frame) actions=\(actionInScreen) option-screen=\(screenPoint) selected=\(model.selection)")
        }
    }

    func testScrollMenuKeyboardSelectionAndEscapeWithoutTakingKeyWindow() throws {
        try withSheet(scroll: true) { model, sheet, _ in
            let originalKey = NSApp.keyWindow
            model.open = "Expiry"
            settle()
            let menu = try XCTUnwrap(sheet.childWindows?.first)
            XCTAssertTrue(sheet.frame.contains(menu.frame))
            XCTAssertGreaterThan(menu.frame.height, 64, "must escape the clipped ScrollView")
            key(125, characters: "\u{f701}", in: sheet)
            key(36, characters: "\r", in: sheet)
            XCTAssertEqual(model.selection, 1, "Down then Return selects the second option")
            XCTAssertNil(model.open)
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
            XCTAssertTrue(NSApp.keyWindow === originalKey, "must not steal keyboard focus")
            model.open = "Expiry"
            settle()
            key(53, characters: "\u{1b}", in: sheet)
            XCTAssertNil(model.open, "Escape dismisses the detached menu")
            XCTAssertEqual(model.selection, 1, "dismissal must not select")
        }
    }

    func testDisabledAndThemeSwitchDismissRatherThanReopenStaleMenu() throws {
        try withSheet(scroll: false) { model, sheet, _ in
            model.open = "Expiry"
            settle()
            XCTAssertNotNil(sheet.childWindows?.first)
            model.enabled = false
            settle()
            XCTAssertNil(model.open, "disabling must clear the shared open binding")
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
            model.enabled = true
            settle()
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true, "reenabling must not reopen")
            model.open = "Expiry"
            settle()
            model.theme = .standard
            settle()
            XCTAssertNil(model.open, "leaving Retro must clear its menu binding")
            XCTAssertEqual(model.selection, 0)
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
        }
    }

    func testOversizedMenuScrollsKeyboardHighlightIntoVisibleRegion() throws {
        try withSheet(scroll: true) { model, sheet, _ in
            model.manyOptions = true
            model.selection = 38
            model.open = "Expiry"
            // Presenting and scrolling a 40-row menu can take longer than one
            // fixed settle on a busy Mac (#124): wait for each state, bounded.
            settle(until: { (sheet.childWindows?.first?.contentView as? NSScrollView)?.documentVisibleRect.minY ?? 0 > 600 })
            let menu = try XCTUnwrap(sheet.childWindows?.first)
            let scroll = try XCTUnwrap(menu.contentView as? NSScrollView, "a bounded menu must scroll, not cut off choices")
            let document = try XCTUnwrap(scroll.documentView)
            func state() -> String {
                "menu \(menu.frame) sheet \(sheet.frame) visible \(scroll.documentVisibleRect) document \(document.frame) "
                    + "selection \(model.selection) open \(model.open ?? "nil") key \(NSApp.keyWindow.map { "\($0.windowNumber)" } ?? "nil") "
                    + "front \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") mouse \(NSEvent.mouseLocation)"
            }
            XCTAssertTrue(sheet.frame.contains(menu.frame), state())
            XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height, state())
            XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 600, "initial selected row must be visible: \(state())")
            key(125, characters: "\u{f701}", in: sheet)
            settle(until: { scroll.documentVisibleRect.maxY > document.frame.height - 30 })
            XCTAssertGreaterThan(scroll.documentVisibleRect.maxY, document.frame.height - 30, state())
            key(49, characters: " ", in: sheet)
            settle(until: { model.open == nil })
            XCTAssertEqual(model.selection, 39, state())
            XCTAssertNil(model.open, state())
        }
    }

    func testBottomEdgeSheetMenuEscapesAncestorsAndFlipsAboveButton() throws {
        try bottomSheetEvidence()
    }

    func testAppDeactivationDismissesAndDoesNotReopenMenu() throws {
        try withSheet(scroll: false) { model, sheet, _ in
            model.open = "Expiry"
            settle()
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            settle()
            XCTAssertNil(model.open)
            XCTAssertTrue(sheet.childWindows?.isEmpty ?? true)
        }
    }

    func testNativePopupAccessibilityWhenFixtureRuntimeExposesTree() throws {
        try withSheet(scroll: false) { model, sheet, host in
            model.theme = .standard
            settle()
            let native = offscreenAccessibilityNodes(host, sheet: sheet).filter { $0.accessibilityRole() == .popUpButton }
            guard !native.isEmpty else {
                throw XCTSkip("AppKit returns no SwiftUI AX children even for the unchanged native Standard picker in this nonactivated fixture. Live VoiceOver gate requires separately authorized screen QA.")
            }
            XCTAssertEqual(native.count, 1)
            model.theme = .retro
            settle()
            XCTAssertEqual(offscreenAccessibilityNodes(host, sheet: sheet).filter { $0.accessibilityRole() == .popUpButton }.count, 1)
        }
    }

    private func bottomSheetEvidence() throws {
        try withSheet(scroll: false) { model, sheet, _ in
            XCTAssertNotNil(sheet.sheetParent, "fixture must be an actual native sheet")
            model.open = "Expiry"
            settle()
            let menu = try XCTUnwrap(sheet.childWindows?.first, "an inline overlay cannot escape sheet clipping/stacking")
            XCTAssertTrue(menu is NSPanel)
            XCTAssertTrue(sheet.frame.contains(menu.frame), "menu must fit the sheet, rather than clip at its bottom")
            XCTAssertEqual(menu.alphaValue, 0, "fixture must not appear on owner's screen")
            XCTAssertGreaterThan(menu.frame.height, 80, "all four rows must be present")
            XCTAssertNotNil(menu.contentView?.hitTest(NSPoint(x: 30, y: 15)), "options must receive hits in their own window")
            print("NATIVE bottom-sheet frame=\(sheet.frame) menu=\(menu.frame) scale=\(menu.backingScaleFactor)")
        }
    }
}

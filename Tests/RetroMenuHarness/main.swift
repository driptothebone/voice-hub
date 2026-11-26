import AppKit
import SwiftUI

@MainActor final class Model: ObservableObject {
    @Published var selection = 0
    @Published var open: String?
    @Published var theme = VisualTheme.retro
    @Published var enabled = true
    @Published var many = false
    @Published var grouped = false
    @Published var kind = false
    @Published var top = false
}
struct Fixture: View {
    @ObservedObject var model: Model
    let brand: TicToolsBrand
    @ViewBuilder var picker: some View {
        if model.grouped {
            ThemedMenuPicker("Choice", selection: $model.selection,
                groups: model.many ? (0..<10).map { group in
                    ThemedMenuGroup("Accent \(group)", choices: (0..<4).map {
                        ThemedMenuChoice(group * 4 + $0, "Voice \(group * 4 + $0)")
                    })
                } : [ThemedMenuGroup("American", choices: [.init(0, "River"), .init(1, "Emma")]),
                     ThemedMenuGroup("British", choices: [.init(2, "Alice"), .init(3, "George")])],
                openMenu: $model.open)
        } else if model.kind {
            ThemedMenuPicker("Choice", selection: $model.selection,
                choices: [.init(0, "Copy/Paste"), .init(1, "Switch", isEnabled: false)],
                openMenu: $model.open)
        } else {
            ThemedMenuPicker("Choice", selection: $model.selection,
                options: model.many ? (0..<40).map { ($0, "Option \($0)") }
                    : [(0, "Never"), (1, "24 hours"), (2, "7 days"), (3, "30 days")],
                openMenu: $model.open)
        }
    }
    var body: some View {
        VStack(spacing: 8) {
            Text("Synthetic dropdown regression").font(.headline)
            if !model.top { Spacer() }
            ScrollView {
                picker.disabled(!model.enabled)
            }.frame(height: 36).clipped()
            HStack { Button("Cancel") {}; Spacer(); Button("Fixture only") {} }
            if model.top { Spacer() }
        }.padding(16).frame(width: 420, height: 260)
            .themeRoot(brand: brand, theme: model.theme, crtSweepEnabled: false)
    }
}

@main struct RuntimeRegression {
    @MainActor static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
    @MainActor static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
        print("PASS: \(message)"); fflush(stdout)
    }
    @MainActor static func key(_ code: UInt16, _ characters: String, window: NSWindow) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code)!)
        settle()
    }
    @MainActor static func click(_ point: NSPoint, window: NSWindow) {
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        settle()
    }
    @MainActor static func capture(_ view: NSView, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["TIC_TOOLS_MENU_EVIDENCE"] else { return }
        let root = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name + ".png"))
    }
    @MainActor static func standardPixels<V: View>(_ view: V, brand: TicToolsBrand) -> Data {
        let host = NSHostingView(rootView: view.padding(16).frame(width: 320, height: 80)
            .background(Color(nsColor: .windowBackgroundColor))
            .themeRoot(brand: brand, theme: .standard, crtSweepEnabled: false))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 80)
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = bitmap.representation(using: .png, properties: [:])!
        if let path = ProcessInfo.processInfo.environment["TIC_TOOLS_MENU_EVIDENCE"] {
            let root = URL(fileURLWithPath: path)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try! data.write(to: root.appendingPathComponent("standard-" + String(describing: V.self).prefix(40).replacingOccurrences(of: "/", with: "_") + ".png"))
        }
        return data
    }
    @MainActor static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let name = CommandLine.arguments.dropFirst().first ?? "voice-hub"
        let brand: TicToolsBrand = name == "snippet-bar" ? .snippetBar : name == "services-hub" ? .servicesHub : .voiceHub
        let model = Model()
        let bareKind = Picker("Kind", selection: Binding.constant(0)) {
            Text("Copy/Paste").tag(0)
            Text("Switch").tag(1).disabled(true)
        }.pickerStyle(.menu)
        let themedKind = ThemedMenuPicker("Kind", selection: Binding.constant(0),
            choices: [.init(0, "Copy/Paste"), .init(1, "Switch", isEnabled: false)], labelsHidden: false)
        check(standardPixels(bareKind, brand: brand) == standardPixels(themedKind, brand: brand),
              "Standard Kind exactly matches original native picker pixels")
        let groups = [("American", [(0, "River"), (1, "Emma")]), ("British", [(2, "Alice"), (3, "George")])]
        let bareGrouped = Picker("Voice", selection: Binding.constant(0)) {
            ForEach(groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1.indices, id: \.self) { index in
                        Text(verbatim: group.1[index].1).tag(group.1[index].0)
                    }
                }
            }
        }.labelsHidden().pickerStyle(.menu).fixedSize()
        let themedGrouped = ThemedMenuPicker("Voice", selection: Binding.constant(0), groups: [
            .init("American", choices: [.init(0, "River"), .init(1, "Emma")]),
            .init("British", choices: [.init(2, "Alice"), .init(3, "George")])])
        check(standardPixels(bareGrouped, brand: brand) == standardPixels(themedGrouped, brand: brand),
              "Standard grouped Voice exactly matches original native picker pixels")
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        parent.alphaValue = 0
        sheet.alphaValue = 0
        let host = NSHostingView(rootView: Fixture(model: model, brand: brand))
        sheet.contentView = host
        parent.orderFront(nil)
        parent.beginSheet(sheet)
        settle()
        defer { model.open = nil; settle(); parent.endSheet(sheet); sheet.orderOut(nil); parent.orderOut(nil) }
        model.theme = .standard
        settle()
        try capture(host, "\(name)-standard")
        model.theme = .retro
        settle()
        try capture(host, "\(name)-retro-closed")
        let keyBefore = NSApp.keyWindow
        model.open = "Choice"
        settle()
        check(sheet.childWindows?.count == 1, "one detached popup escapes clipped ScrollView")
        let menu = sheet.childWindows!.first!
        check(sheet.frame.contains(menu.frame), "bottom-edge popup fits the sheet")
        check(menu.frame.height > 80, "all four options fit beyond 36-point scroll viewport")
        check(menu.alphaValue == 0, "fixture remains invisible")
        try capture(menu.contentView!, "\(name)-retro-open")
        key(125, "\u{f701}", window: sheet)
        key(36, "\r", window: sheet)
        check(model.selection == 1 && model.open == nil, "Down/Return selects and dismisses")
        check(NSApp.keyWindow === keyBefore, "popup never takes keyboard focus")
        model.open = "Choice"; settle()
        key(53, "\u{1b}", window: sheet)
        check(model.selection == 1 && model.open == nil, "Escape dismisses without selection")
        model.open = "Choice"; settle()
        model.enabled = false; settle()
        check(model.open == nil && (sheet.childWindows?.isEmpty ?? true), "disable closes popup")
        model.enabled = true; settle()
        check(sheet.childWindows?.isEmpty ?? true, "reenable does not reopen stale popup")
        model.open = "Choice"; settle()
        model.theme = .standard; settle()
        check(model.open == nil && (sheet.childWindows?.isEmpty ?? true), "Standard theme uses native picker and closes CRT popup")
        model.theme = .retro; model.many = true; model.selection = 38; model.open = "Choice"; settle()
        guard let scroll = sheet.childWindows?.first?.contentView as? NSScrollView else { fatalError("bounded menu must scroll") }
        check(scroll.documentView!.frame.height > scroll.contentView.bounds.height, "long list scrolls instead of clipping")
        check(scroll.documentVisibleRect.minY > 600, "selected long-list option is visible")
        key(125, "\u{f701}", window: sheet); key(49, " ", window: sheet)
        check(model.selection == 39 && model.open == nil, "long-list Down/Space reaches last row")
        model.open = "Choice"; settle()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp); settle()
        check(model.open == nil && (sheet.childWindows?.isEmpty ?? true), "deactivation dismisses popup")
        model.many = false; model.grouped = true; model.selection = 0; settle(); model.open = "Choice"; settle()
        let groupedMenu = sheet.childWindows!.first!
        check(groupedMenu.frame.height > 140, "both group headings remain rendered")
        try capture(groupedMenu.contentView!, "\(name)-grouped-open")
        click(NSPoint(x: 40, y: groupedMenu.frame.height - 14), window: groupedMenu)
        check(model.selection == 0 && model.open == "Choice", "pointer cannot select first heading")
        key(125, "\u{f701}", window: sheet); key(125, "\u{f701}", window: sheet)
        key(36, "\r", window: sheet)
        check(model.selection == 2 && model.open == nil, "keyboard skips British heading and preserves value identity")
        model.open = "Choice"; settle()
        click(NSPoint(x: 380, y: 15), window: sheet)
        check(model.open == nil && (sheet.childWindows?.isEmpty ?? true), "outside pointer dismisses")
        model.top = true; model.open = "Choice"; settle()
        let topMenu = sheet.childWindows!.first!
        func anchors(_ view: NSView) -> [NSView] {
            (String(describing: type(of: view)) == "Anchor" ? [view] : []) + view.subviews.flatMap(anchors)
        }
        let anchor = anchors(host).first!
        let topButton = sheet.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        print("GEOMETRY top button=\(topButton) menu=\(topMenu.frame) sheet=\(sheet.frame)")
        check(topMenu.frame.maxY <= topButton.minY && sheet.frame.contains(topMenu.frame), "top-edge popup flips below and remains bounded")
        model.open = nil; settle(); model.many = true; model.selection = 38; model.open = "Choice"; settle()
        let groupedScroll = sheet.childWindows!.first!.contentView as! NSScrollView
        let selectedRect = NSRect(x: 0, y: groupedScroll.documentView!.frame.height - 51, width: 1, height: 24)
        check(groupedScroll.documentVisibleRect.contains(selectedRect), "entire selected row is visible after unequal-height headings")
        let borderBitmap = groupedScroll.bitmapImageRepForCachingDisplay(in: groupedScroll.bounds)!
        groupedScroll.cacheDisplay(in: groupedScroll.bounds, to: borderBitmap)
        let topEdge = borderBitmap.colorAt(x: borderBitmap.pixelsWide / 2, y: 0)!.usingColorSpace(.deviceRGB)!
        let bottomEdge = borderBitmap.colorAt(x: borderBitmap.pixelsWide / 2, y: borderBitmap.pixelsHigh - 1)!.usingColorSpace(.deviceRGB)!
        let edgeDelta = abs(topEdge.redComponent - bottomEdge.redComponent)
            + abs(topEdge.greenComponent - bottomEdge.greenComponent) + abs(topEdge.blueComponent - bottomEdge.blueComponent)
        // The 85%-opaque accent blends with highlighted/unhighlighted rows;
        // allow that small RGB variation without allowing a missing dark edge.
        let peak = max(topEdge.redComponent, topEdge.greenComponent, topEdge.blueComponent)
        check(edgeDelta < 0.12 && peak > 0.3, "overflow viewport retains matching top and bottom accent borders")
        key(125, "\u{f701}", window: sheet)
        check(groupedScroll.documentVisibleRect.maxY >= groupedScroll.documentView!.frame.height - 3,
              "entire highlighted last grouped row scrolls into view")
        key(49, " ", window: sheet)
        check(model.selection == 39 && model.open == nil, "last grouped row remains reachable with Space")
        model.grouped = false; model.kind = true; model.many = false; model.selection = 0; settle(); model.open = "Choice"; settle()
        let kindMenu = sheet.childWindows!.first!
        try capture(kindMenu.contentView!, "\(name)-disabled-kind-open")
        click(NSPoint(x: 40, y: kindMenu.frame.height - 39), window: kindMenu)
        check(model.selection == 0 && model.open == "Choice", "disabled Switch remains visible but ignores pointer")
        key(125, "\u{f701}", window: sheet); key(36, "\r", window: sheet)
        check(model.selection == 0 && model.open == nil, "disabled Switch is skipped by Down/Return")
        model.selection = 1; model.open = "Choice"; settle()
        key(49, " ", window: sheet)
        check(model.selection == 0 && model.open == nil, "disabled checked choice is not initial keyboard target")
        print("PASS \(name): production-control runtime regression; no live data, preferences, app activation or services")
    }
}

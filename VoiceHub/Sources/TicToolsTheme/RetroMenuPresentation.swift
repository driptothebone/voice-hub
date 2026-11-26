import AppKit
import SwiftUI

/// A separate, nonactivating child window: unlike a SwiftUI overlay it is not
/// clipped or stacked by a SettingsGroup, ScrollView or sheet content view.
struct RetroMenuPresentation<Content: View>: NSViewRepresentable {
    var isPresented: Bool
    let content: Content
    var onKey: (UInt16) -> Bool
    var onDismiss: () -> Void
    var highlightedRow: Int?
    var rowCount: Int
    var highlightedRect: CGRect? = nil
    @Environment(\.ticToolsBrand) private var brand

    /// Chrome belongs to the viewport, not its scrolling document. Otherwise
    /// long menus scroll their top/bottom outline out of view.
    final class BorderView: NSView {
        var color = NSColor.clear { didSet { needsDisplay = true } }
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            color.setStroke()
            let outline = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
            outline.lineWidth = 1
            outline.stroke()
        }
    }
    final class MenuScrollView: NSScrollView {
        let border = BorderView()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            addSubview(border, positioned: .above, relativeTo: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func layout() {
            super.layout()
            border.frame = bounds
        }
    }

    final class Anchor: NSView {
        var refresh: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh?() }
        override func layout() { super.layout(); refresh?() }
    }

    final class MenuPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    @MainActor final class Coordinator {
        weak var anchor: Anchor?
        var panel: MenuPanel?
        var host: NSHostingView<Content>?
        var presented = false
        var onKey: (UInt16) -> Bool = { _ in false }
        var onDismiss: () -> Void = {}
        var keyMonitor: Any?
        var observations: [NSObjectProtocol] = []
        let scroll = MenuScrollView()
        var highlightedRow: Int?
        var rowCount = 0
        var highlightedRect: CGRect?

        func update(content: Content, presented: Bool) {
            self.presented = presented
            if let host { host.rootView = content }
            else { host = NSHostingView(rootView: content) }
            refresh()
        }

        func refresh() {
            guard presented, let anchor, let owner = anchor.window, let host,
                  anchor.bounds.width > 0, anchor.bounds.height > 0 else { close(); return }
            let button = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let windowBounds = owner.convertToScreen(owner.contentLayoutRect)
            let visible = owner.screen?.visibleFrame ?? windowBounds
            let intersection = windowBounds.intersection(visible)
            let available = intersection.isEmpty ? visible : intersection
            let size = host.fittingSize
            let width = min(max(button.width, size.width), available.width)
            let gap: CGFloat = 3
            let below = max(0, button.minY - available.minY - gap)
            let above = max(0, available.maxY - button.maxY - gap)
            let height = min(size.height, max(below, above))
            guard height > 0, width > 0 else { close(); return }
            let y = below >= height || below >= above
                ? button.minY - gap - height : button.maxY + gap
            let frame = NSRect(x: min(max(button.minX, available.minX), available.maxX - width),
                               y: min(max(y, available.minY), available.maxY - height),
                               width: width, height: height)
            let menu: MenuPanel
            if let panel { menu = panel }
            else {
                menu = MenuPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
                menu.isReleasedWhenClosed = false
                menu.isOpaque = false
                menu.backgroundColor = .clear
                menu.hasShadow = true
                menu.hidesOnDeactivate = true
                menu.isFloatingPanel = true
                scroll.drawsBackground = false
                scroll.borderType = .noBorder
                scroll.autohidesScrollers = true
                scroll.scrollerStyle = .overlay
                scroll.documentView = host
                menu.contentView = scroll
                panel = menu
            }
            menu.appearance = owner.effectiveAppearance
            // Respect hidden/offscreen fixture owners; never activate the app.
            menu.alphaValue = owner.alphaValue
            menu.setFrame(frame, display: true)
            host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: size.height))
            scroll.hasVerticalScroller = size.height > height
            scroll.layoutSubtreeIfNeeded()
            if let highlightedRow, rowCount > 0, size.height > height {
                let rowHeight = (size.height - 6) / CGFloat(rowCount)
                let rect = highlightedRect ?? NSRect(x: 0, y: 3 + CGFloat(highlightedRow) * rowHeight,
                                                     width: width, height: rowHeight)
                host.scrollToVisible(rect)
            }
            if menu.parent !== owner {
                menu.parent?.removeChildWindow(menu)
                owner.addChildWindow(menu, ordered: .above)
            }
            menu.orderFront(nil)
            if observations.isEmpty {
                let center = NotificationCenter.default
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                    observations.append(center.addObserver(forName: name, object: owner, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.refresh() }
                    })
                }
                for (name, object) in [(NSApplication.didResignActiveNotification, NSApp as AnyObject),
                                       (NSWindow.willCloseNotification, owner as AnyObject),
                                       (NSWindow.didResignKeyNotification, owner as AnyObject)] {
                    observations.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.onDismiss()
                            self?.close()
                        }
                    })
                }
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                    guard let self, self.presented, let anchor = self.anchor,
                          let owner = anchor.window else { return event }
                    if event.type == .keyDown {
                        guard event.window === owner || event.window === self.panel,
                              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
                        return self.onKey(event.keyCode) ? nil : event
                    }
                    if event.window === self.panel { return event }
                    let button = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                    let point = event.window?.convertPoint(toScreen: event.locationInWindow)
                    if event.window !== owner || !button.contains(point ?? NSEvent.mouseLocation) {
                        self.onDismiss()
                        self.close()
                    }
                    return event
                }
            }
        }

        func close() {
            observations.forEach { NotificationCenter.default.removeObserver($0) }
            observations.removeAll()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        context.coordinator.anchor = anchor
        anchor.refresh = { [weak coordinator = context.coordinator] in coordinator?.refresh() }
        return anchor
    }
    func updateNSView(_ view: Anchor, context: Context) {
        context.coordinator.onKey = onKey
        context.coordinator.onDismiss = onDismiss
        context.coordinator.highlightedRow = highlightedRow
        context.coordinator.rowCount = rowCount
        context.coordinator.highlightedRect = highlightedRect
        context.coordinator.scroll.border.color = NSColor(brand.accentColor.opacity(0.85))
        context.coordinator.update(content: content, presented: isPresented)
        // SwiftUI can relocate an unchanged-size anchor after updateNSView.
        // Re-anchor after that layout transaction, not at its previous position.
        DispatchQueue.main.async { [weak coordinator = context.coordinator] in coordinator?.refresh() }
    }
    static func dismantleNSView(_ view: Anchor, coordinator: Coordinator) {
        view.refresh = nil
        coordinator.close()
    }
}

import AppKit
import ApplicationServices

/// Transient on-screen feedback showing WHERE a dictation will be delivered.
///
/// Trust problem this solves: the target window is captured silently, and the
/// user only discovers which window was chosen when text appears in it. These
/// overlays surface the capture the moment it happens — a border flash on the
/// exact target window plus a small HUD pill naming it — so a wrong target is
/// visible BEFORE any text is pasted, and the user can cancel and re-aim.
///
/// Both overlays are non-activating, click-through panels: they must never
/// steal focus (that would corrupt the very capture they are reporting on).
enum TargetOverlay {

    // Strong refs so in-flight panels aren't deallocated mid-animation; a new
    // show tears down the previous panel of the same kind first.
    private static var flashPanel: NSPanel?
    private static var bannerPanel: NSPanel?

    // MARK: - Window border flash

    /// Flash a colored border around the captured target window (~1.2s).
    /// No-op when the window's screen frame can't be read via AX.
    static func flashWindow(_ window: AXUIElement) {
        guard let frame = screenFrame(of: window) else { return }
        DispatchQueue.main.async { showFlash(cocoaFrame: frame) }
    }

    private static func showFlash(cocoaFrame: NSRect) {
        flashPanel?.orderOut(nil)
        flashPanel = nil

        let inset = cocoaFrame.insetBy(dx: -4, dy: -4)
        let panel = makeOverlayPanel(frame: inset)
        let border = BorderView(frame: NSRect(origin: .zero, size: inset.size))
        panel.contentView = border
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        flashPanel = panel

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }, completionHandler: {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.9
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: {
                if flashPanel === panel {
                    panel.orderOut(nil)
                    flashPanel = nil
                }
            })
        })
    }

    private final class BorderView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            // Discreet Apple-like highlight (S53, user request — the orange was
            // too loud): a soft white line inside a faint dark halo, so the
            // flash stays legible on BOTH light and dark windows — plain white
            // disappears on light backgrounds, plain gray on dark ones.
            let rect = bounds.insetBy(dx: 3, dy: 3)
            let halo = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            halo.lineWidth = 7
            NSColor.black.withAlphaComponent(0.3).setStroke()
            halo.stroke()
            let line = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            line.lineWidth = 3.5
            NSColor.white.withAlphaComponent(0.9).setStroke()
            line.stroke()
        }
    }

    // MARK: - HUD pill

    /// Show a small pill naming the dictation target (e.g.
    /// "🎤 → Terminal — ~/code/my-project"). When the target window's screen
    /// frame is known the pill appears top-center ON that window — where the
    /// user's eyes already are (and on the right display; `NSScreen.main` for
    /// a key-window-less menu-bar app falls back to the PRIMARY display, which
    /// may not be the one being worked on). Fades after ~2.5s.
    static func showBanner(_ text: String, near windowFrame: NSRect? = nil) {
        DispatchQueue.main.async { showBannerNow(text, near: windowFrame) }
    }

    private static func showBannerNow(_ text: String, near windowFrame: NSRect?) {
        bannerPanel?.orderOut(nil)
        bannerPanel = nil

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.sizeToFit()

        let hPad: CGFloat = 14, vPad: CGFloat = 8
        let maxWidth: CGFloat = 460
        let width = min(label.frame.width, maxWidth - 2 * hPad)
        let size = NSSize(width: width + 2 * hPad, height: label.frame.height + 2 * vPad)

        let origin: NSPoint
        if let wf = windowFrame {
            let screen = NSScreen.screens.first { $0.frame.intersects(wf) } ?? NSScreen.main
            var x = wf.midX - size.width / 2
            var y = wf.maxY - size.height - 10
            if let vis = screen?.visibleFrame {
                x = min(max(x, vis.minX + 8), vis.maxX - size.width - 8)
                y = min(max(y, vis.minY + 8), vis.maxY - size.height - 8)
            }
            origin = NSPoint(x: x, y: y)
        } else {
            guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
            origin = NSPoint(x: screen.visibleFrame.maxX - size.width - 16,
                             y: screen.visibleFrame.maxY - size.height - 12)
        }
        let panel = makeOverlayPanel(frame: NSRect(origin: origin, size: size))

        // Plain layer-backed pill. Deliberately NOT NSVisualEffectView: inside a
        // borderless transparent non-activating panel its behind-window blending
        // can silently render nothing (S53 field report — the pill never
        // appeared), so draw the background ourselves.
        let background = NSView(frame: NSRect(origin: .zero, size: size))
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        background.layer?.cornerRadius = size.height / 2
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 1
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        label.frame = NSRect(x: hPad, y: vPad, width: width, height: label.frame.height)
        background.addSubview(label)
        panel.contentView = background

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        bannerPanel = panel

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 1
        }, completionHandler: {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                guard bannerPanel === panel else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.4
                    panel.animator().alphaValue = 0
                }, completionHandler: {
                    if bannerPanel === panel {
                        panel.orderOut(nil)
                        bannerPanel = nil
                    }
                })
            }
        })
    }

    // MARK: - Target label

    /// Human-readable "where will this land" label: app name plus the window's
    /// document (abbreviated path — for Terminal that's the cwd, which is how
    /// two windows of one app are told apart) or, failing that, its title.
    /// Symbol-only framing ("🎤 → …") keeps it language-neutral.
    static func targetLabel(name: String, fingerprint: TargetFingerprint) -> String {
        if let doc = fingerprint.document {
            return "\(name) — \(abbreviatePath(doc))"
        }
        if let title = fingerprint.windowTitle, title != name {
            return "\(name) — \(title)"
        }
        return name
    }

    private static func abbreviatePath(_ doc: String) -> String {
        var path = doc
        if path.hasPrefix("file://") {
            path = String(path.dropFirst("file://".count))
            path = path.removingPercentEncoding ?? path
        }
        let home = NSHomeDirectory()
        if path.hasPrefix(home) { path = "~" + path.dropFirst(home.count) }
        if path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    // MARK: - Shared

    private static func makeOverlayPanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        return panel
    }

    /// AX window frame (top-left-origin global coords) converted to Cocoa
    /// bottom-left-origin screen coords. Internal so callers can anchor the
    /// banner to the target window's actual screen position.
    static func screenFrame(of window: AXUIElement) -> NSRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posValue = posRef, CFGetTypeID(posValue) == AXValueGetTypeID(),
              let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0
        else { return nil }
        // The primary screen (origin of the global AX coordinate space) is the
        // one whose Cocoa frame origin is (0,0) — not necessarily NSScreen.main.
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens.first else { return nil }
        let cocoaY = primary.frame.maxY - (pos.y + size.height)
        return NSRect(x: pos.x, y: cocoaY, width: size.width, height: size.height)
    }
}

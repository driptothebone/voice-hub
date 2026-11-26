import AppKit
import SwiftUI

// MARK: - Shared panel chrome (owner 2026-10-09)
//
// One Settings button and one footer link for every tic-tools app, so the
// menu-bar panels and desktop windows can never drift apart again:
//
// - Settings: the WIDE RECTANGLE gear (Visualizer / Services Hub look), never
//   the square one. The kit's small themed button: thin outline, dark opaque
//   floor in Retro, the native small bordered button in Standard. Lit in the
//   app colour while Settings is on screen; the same button returns.
// - Footer: "Dashboard" (bottom left) and "Quit" (bottom right) are small,
//   regular-weight, grey text, the app colour on hover. Never white, never
//   bold, never boxed.

/// The Settings gear for panel headers and desktop window headers.
public struct TicToolsSettingsButton: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    private let selected: Bool
    private let help: String
    private let action: () -> Void

    /// `help` is the localized tooltip / VoiceOver label ("Settings", or
    /// "Back" while `selected`).
    public init(selected: Bool = false, help: String, action: @escaping () -> Void) {
        self.selected = selected
        self.help = help
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: selected ? "gearshape.fill" : "gearshape")
                .font(.caption)
                .foregroundStyle(selected ? AnyShapeStyle(brand.accentColor)
                                 : (theme.isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary)))
                .accessibilityHidden(true)
        }
        .buttonStyle(.themed)
        .controlSize(.small)
        // Opaque floor under the kit's translucent Retro fill, so the CRT grid
        // never shows through the button.
        .background { if theme.isRetro { CRTPalette.floor } }
        .overlay {
            if selected && theme.isRetro {
                Rectangle().strokeBorder(brand.accentColor.opacity(0.8), lineWidth: 1).allowsHitTesting(false)
            }
        }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Bottom-left "Dashboard" and bottom-right "Quit" in every panel footer.
public struct TicToolsFooterLink: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @State private var hovered = false
    private let title: String
    private let help: String?
    /// Lit from outside (keyboard highlight in Snippet Bar's panel).
    private let highlighted: Bool
    private let action: () -> Void

    public init(_ title: String, help: String? = nil, highlighted: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.help = help
        self.highlighted = highlighted
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(theme.isRetro ? .system(.caption, design: .monospaced) : .caption)
                .fontWeight(.regular)
                .foregroundStyle(hovered || highlighted ? AnyShapeStyle(brand.accentColor)
                                 : (theme.isRetro ? AnyShapeStyle(TicToolsFooterLink.retroGrey) : AnyShapeStyle(.secondary)))
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help ?? title)
    }

    /// The Services Hub 1.3.5 footer grey the owner approved (`themedText(.caption)`).
    public static let retroGrey = CRTPalette.muted
}

// MARK: - One running copy

/// A second copy (for example one started from a mounted DMG while the
/// installed app runs) hands over to the running one and quits.
public enum TicToolsSingleInstance {
    /// Call first thing at launch. Returns true when another copy of this app
    /// (same bundle identifier, different process) is running: that copy is
    /// asked to show itself and the caller should exit. Never fires outside a
    /// real `.app` bundle (tests, renders, `swift run`).
    @MainActor
    @discardableResult
    public static func handOffIfAlreadyRunning(exitWhenHandedOff: Bool = true) -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let identifier = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .first(where: { $0.processIdentifier != me && !$0.isTerminated }) else { return false }
        // Opening the running copy's own bundle sends it a reopen event: the
        // app's normal "launched again" path (bring the window back).
        if let url = other.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                if exitWhenHandedOff { exit(0) }
            }
        } else {
            other.activate()
            if exitWhenHandedOff { exit(0) }
        }
        return true
    }
}

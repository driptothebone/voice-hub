import SwiftUI

// MARK: - Text roles

/// The few text roles the Retro skin restyles. Each role's Standard look is a
/// plain system style the call site can override with `standard:` (so an app
/// keeps exactly the font it used before adopting the kit). The app name is
/// not a role: use `TicToolsWordmark`, which draws the approved title.
public enum ThemedTextRole: Sendable {
    /// Section, panel and page headers. Retro: 8pt pixel face (one point per
    /// font pixel, crisp), upper case, soft accent glow. Standard: headline.
    case heading
    /// Helper and secondary copy. Retro: monospaced caption in the legible
    /// muted colour. Standard: caption, secondary.
    case caption
    /// Row and control labels. Retro: monospaced callout, primary. Standard: callout.
    case label
    /// Tooltip and hint-card copy. Retro: 10pt monospaced, muted. Standard:
    /// caption, secondary.
    case tooltip
    /// Compact counts and figures. Retro: 8pt pixel face (Visualizer's compact
    /// counts). Standard: monospaced caption, medium.
    case count

    var standardFont: Font {
        switch self {
        case .heading: return .headline
        case .caption, .tooltip: return .caption
        case .label: return .callout
        case .count: return .system(.caption, design: .monospaced).weight(.medium)
        }
    }
}

private struct ThemedTextModifier: ViewModifier {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    let role: ThemedTextRole
    let standard: Font?

    func body(content: Content) -> some View {
        let retro = theme.isRetro
        switch role {
        case .heading:
            // `.fontDesign(nil)`: the Retro root's `.monospaced` would otherwise
            // replace the pixel face with SF Mono. The Standard root's design is
            // nil already. Standard leaves the inherited text case alone.
            content
                .font(retro ? TicToolsPixelFont.font(size: 8) : (standard ?? role.standardFont))
                .fontDesign(nil)
                .transformEnvironment(\.textCase) { if retro { $0 = .uppercase } }
                .shadow(color: retro ? brand.accentColor.opacity(0.35) : .clear, radius: retro ? 5 : 0)
        case .caption:
            content
                .font(retro ? .system(.caption, design: .monospaced) : (standard ?? role.standardFont))
                .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
        case .label:
            content
                .font(retro ? .system(.callout, design: .monospaced) : (standard ?? role.standardFont))
        case .tooltip:
            content
                .font(retro ? .system(size: 10, design: .monospaced) : (standard ?? role.standardFont))
                .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
        case .count:
            content
                .font(retro ? TicToolsPixelFont.font(size: 8) : (standard ?? role.standardFont))
                .fontDesign(nil)
        }
    }
}

// MARK: - Cards and accent chrome

/// Accent corner ticks, top-left and bottom-right (the web skin's HUD cards).
public struct HUDBrackets: Shape {
    public var arm: CGFloat

    public init(arm: CGFloat = 10) { self.arm = arm }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        return path
    }
}

private struct AccentBracketsModifier: ViewModifier {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    let inset: CGFloat
    var enabled = true

    func body(content: Content) -> some View {
        content.overlay {
            if theme.isRetro && enabled {
                HUDBrackets()
                    .stroke(brand.accentColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .square))
                    .shadow(color: brand.accentColor.opacity(0.5), radius: 3)
                    .padding(inset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A grouped surface. Retro: the square raised panel with a hairline and
/// accent HUD brackets. Standard: a soft rounded box like System Settings.
/// Values on unconditional modifiers, so the content never rebuilds.
private struct ThemedCardModifier: ViewModifier {
    @Environment(\.visualTheme) private var theme
    let padding: CGFloat
    let brackets: Bool

    func body(content: Content) -> some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 8, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(retro ? CRTPalette.panel : Color.primary.opacity(0.04)))
            .overlay(shape.strokeBorder(retro ? CRTPalette.line : Color.primary.opacity(0.08), lineWidth: 1))
            .modifier(AccentBracketsModifier(inset: 0, enabled: brackets))
    }
}

// MARK: - Buttons

/// Retro: Voice Hub's CRT button — a square dark panel with a hairline, the
/// label in monospaced bold; prominent buttons carry the accent in the label
/// and border (a white label on a bright green or yellow fill is unreadable).
/// The label uses `retroAccentText`, the accent lifted to 7:1 on the floor
/// (Voice Hub's red label read dim on its red-tinted fill).
/// A destructive button (`role: .destructive`) is a solid block in the status
/// red with a floor-coloured label, so it never passes for accent chrome (in
/// Voice Hub the accent is red too). Disabled: dimmed, no accent. Small and
/// mini control sizes shrink the label and padding.
/// Standard: exactly the native `.bordered` / `.borderedProminent` button.
///
/// The one place the kit picks between two bodies: a button's look is a
/// leaf with no state to lose, and Standard must be the real system button.
public struct ThemedButtonStyle: PrimitiveButtonStyle {
    let prominent: Bool

    public init(prominent: Bool = false) { self.prominent = prominent }

    public func makeBody(configuration: Configuration) -> some View {
        ThemedButton(configuration: configuration, prominent: prominent)
    }
}

private struct ThemedButton: View {
    @Environment(\.visualTheme) private var theme
    let configuration: PrimitiveButtonStyleConfiguration
    let prominent: Bool

    var body: some View {
        if theme.isRetro {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(CRTButtonStyle(prominent: prominent))
        } else if prominent {
            BorderedProminentButtonStyle().makeBody(configuration: configuration)
        } else {
            BorderedButtonStyle().makeBody(configuration: configuration)
        }
    }
}

private struct CRTButtonStyle: ButtonStyle {
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let small = controlSize == .small || controlSize == .mini
        let destructive = configuration.role == .destructive
        let danger = StatusTone.problem.retroShade.color
        let accent = brand.accentColor
        let pressed = configuration.isPressed && isEnabled
        let label: Color = !isEnabled ? CRTPalette.dim
            : destructive ? RetroTitlePixels.floor.color : (prominent ? brand.retroAccentText.color : CRTPalette.muted)
        let fill: Color = !isEnabled ? CRTPalette.panel
            : destructive ? danger.opacity(pressed ? 0.75 : 1)
            : pressed ? accent.opacity(0.22) : (prominent ? accent.opacity(0.12) : CRTPalette.panel)
        let border: Color = !isEnabled ? CRTPalette.controlLine.opacity(0.6)
            : destructive ? danger : (prominent || pressed ? accent.opacity(0.7) : CRTPalette.controlLine)
        configuration.label
            .font(.system(size: small ? 10 : 12, weight: .bold, design: .monospaced))
            .foregroundStyle(label)
            .padding(.horizontal, small ? 7 : 10)
            .padding(.vertical, small ? 2 : 4)
            .background {
                Rectangle()
                    .fill(fill)
                    .overlay(Rectangle().strokeBorder(border, lineWidth: 1))
            }
            .contentShape(Rectangle())
    }
}

public extension PrimitiveButtonStyle where Self == ThemedButtonStyle {
    /// Retro CRT button; native bordered button in Standard.
    static var themed: ThemedButtonStyle { ThemedButtonStyle() }
    /// Retro CRT button with the accent; native prominent button in Standard.
    static var themedProminent: ThemedButtonStyle { ThemedButtonStyle(prominent: true) }
}

public extension View {
    /// A text role the Retro skin restyles. `standard` overrides the role's
    /// Standard font (default: headline for `.heading`, caption for `.caption`).
    func themedText(_ role: ThemedTextRole, standard: Font? = nil) -> some View {
        modifier(ThemedTextModifier(role: role, standard: standard))
    }

    /// A grouped surface: Retro square panel (+ accent brackets), Standard
    /// rounded box.
    func themedCard(padding: CGFloat = 12, brackets: Bool = true) -> some View {
        modifier(ThemedCardModifier(padding: padding, brackets: brackets))
    }

    /// Accent HUD corner brackets around the view (Retro only), inset from its
    /// edges. Brand / focus chrome — never a status.
    func accentBrackets(inset: CGFloat = 0) -> some View {
        modifier(AccentBracketsModifier(inset: inset))
    }
}

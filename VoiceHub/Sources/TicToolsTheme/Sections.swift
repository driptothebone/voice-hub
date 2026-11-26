import SwiftUI

// MARK: - Pixel section header (Visualizer desktop dashboard)

/// The dashboard's section header, owner favourite: a disclosure chevron, the
/// title in the 8pt pixel face with the accent glow, and a one-line summary
/// on the right (Visualizer `providerHeaderRow`). Retro uses a pixel chevron;
/// Standard is exactly Visualizer's Standard row (SF chevron, subheadline
/// semibold title, caption summary). With `isExpanded` it is a button that
/// toggles it; without, a plain header.
///
/// Put the header and its content in a `.themedSection()` to get the HUD
/// corner brackets around the whole section, as on the dashboard.
public struct ThemedSectionHeader: View {
    @Environment(\.visualTheme) private var theme
    private let title: String
    private let summary: String?
    private let isExpanded: Binding<Bool>?

    public init(_ title: String, summary: String? = nil, isExpanded: Binding<Bool>? = nil) {
        self.title = title
        self.summary = summary
        self.isExpanded = isExpanded
    }

    public var body: some View {
        if let isExpanded {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isExpanded.wrappedValue.toggle() }
            } label: {
                row(expanded: isExpanded.wrappedValue)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded.wrappedValue ? "Collapse \(title)" : "Expand \(title)")
            .accessibilityValue(summary ?? "")
        } else {
            row(expanded: nil)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func row(expanded: Bool?) -> some View {
        let retro = theme.isRetro
        return HStack(spacing: 6) {
            if let expanded {
                ZStack {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .opacity(retro ? 0 : 1)
                    Group {
                        if expanded {
                            PixelChevron().fill(CRTPalette.muted).frame(width: 7, height: 4)
                        } else {
                            PixelChevron(right: true).fill(CRTPalette.muted).frame(width: 4, height: 7)
                        }
                    }
                    .opacity(retro ? 1 : 0)
                }
                .frame(width: 10)
            }
            Text(title)
                .themedText(.heading, standard: .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            if let summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(retro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

// MARK: - HUD brackets / sections

private struct HUDBracketsModifier: ViewModifier {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    let horizontal: CGFloat
    let vertical: CGFloat
    let filled: Bool

    func body(content: Content) -> some View {
        let retro = theme.isRetro
        content
            .background {
                if retro && filled {
                    Rectangle()
                        .fill(CRTPalette.panel)
                        .overlay(Rectangle().strokeBorder(CRTPalette.line, lineWidth: 1))
                        .padding(.horizontal, horizontal)
                        .padding(.vertical, vertical)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if retro {
                    HUDBrackets()
                        .stroke(brand.accentColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .square))
                        .shadow(color: brand.accentColor.opacity(0.5), radius: 3)
                        .padding(.horizontal, horizontal)
                        .padding(.vertical, vertical)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

public extension View {
    /// Accent HUD corner brackets (Retro only), inset from the view's edges —
    /// Visualizer's `retroHUD`. `filled` also lays the raised panel behind it.
    func hudBrackets(horizontal: CGFloat = 8, vertical: CGFloat = 3, filled: Bool = false) -> some View {
        modifier(HUDBracketsModifier(horizontal: horizontal, vertical: vertical, filled: filled))
    }

    /// A dashboard section: horizontal padding and HUD brackets around it, as
    /// Visualizer wraps each provider section. Stack sections with `Divider()`.
    func themedSection() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 2)
            .hudBrackets()
    }
}

// MARK: - List row

/// One row of a list: title (+ detail) on the left, any trailing content on
/// the right. Selected — Retro: an accent wash with a 2pt accent bar on the
/// left (Visualizer's menu highlight); Standard: like a native source list,
/// in the app's Standard accent (or the system selection colour when the owner
/// chose "System accent"), with white or black text, whichever reads better
/// on it.
public struct ThemedListRow<Leading: View, Trailing: View>: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.ticToolsAccentChoice) private var accentChoice
    @Environment(\.colorScheme) private var colorScheme
    private let title: String
    private let detail: String?
    private let isSelected: Bool
    private let leading: Leading
    private let trailing: Trailing

    public init(_ title: String, detail: String? = nil, isSelected: Bool = false,
                @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.isSelected = isSelected
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let retro = theme.isRetro
        let selectedStandard = isSelected && !retro
        let appAccent = accentChoice == .app
        let selectionShade = brand.standardAccent(dark: colorScheme == .dark)
        let onSelection: Color = appAccent && TicToolsBrand.contrast(selectionShade, RetroTitlePixels.floor)
            > TicToolsBrand.contrast(selectionShade, .white) ? .black : .white
        let selectionFill = appAccent ? selectionShade.color : Color(nsColor: .selectedContentBackgroundColor)
        HStack(spacing: 8) {
            leading
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(selectedStandard ? onSelection : Color.primary)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(selectedStandard ? AnyShapeStyle(onSelection.opacity(0.85))
                                         : (retro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary)))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing
                .foregroundStyle(selectedStandard ? AnyShapeStyle(onSelection) : AnyShapeStyle(.secondary))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: retro ? 0 : 6, style: .continuous)
                .fill(isSelected ? (retro ? brand.accentColor.opacity(0.16) : selectionFill) : Color.clear)
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(brand.accentColor).frame(width: 2).opacity(retro && isSelected ? 1 : 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

public extension ThemedListRow where Leading == EmptyView {
    init(_ title: String, detail: String? = nil, isSelected: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.init(title, detail: detail, isSelected: isSelected, leading: { EmptyView() }, trailing: trailing)
    }
}

public extension ThemedListRow where Leading == EmptyView, Trailing == EmptyView {
    init(_ title: String, detail: String? = nil, isSelected: Bool = false) {
        self.init(title, detail: detail, isSelected: isSelected, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

// MARK: - Empty state

/// Nothing to show yet. Standard: the native `ContentUnavailableView` with
/// an SF Symbol (in-app only, never the logo). Retro: the brand's pixel logo
/// as a dim one-colour mark, the title as a pixel heading and the message in
/// the caption role, optionally an action.
public struct ThemedEmptyState<Actions: View>: View {
    @Environment(\.visualTheme) private var theme
    private let title: String
    private let message: String
    private let systemImage: String
    private let actions: Actions

    public init(_ title: String, message: String, systemImage: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actions = actions()
    }

    public var body: some View {
        if theme.isRetro {
            VStack(spacing: 10) {
                TicToolsPixelLogo(cell: 2, monochrome: CRTPalette.dim.opacity(0.55))
                Text(title).themedText(.heading).foregroundStyle(.primary)
                Text(message)
                    .themedText(.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                actions
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        } else {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                Text(message)
            } actions: {
                actions
            }
        }
    }
}

public extension ThemedEmptyState where Actions == EmptyView {
    init(_ title: String, message: String, systemImage: String) {
        self.init(title, message: message, systemImage: systemImage, actions: { EmptyView() })
    }
}

// MARK: - Tooltip

/// An in-window hint card (hover details, chart callouts). Retro: the square
/// floating panel with an accent hairline and a monospaced caption, like the
/// Retro menu panel. Standard: a small rounded material card. For a plain
/// hover hint on a control use `.help(_:)`: macOS draws that tooltip itself,
/// in both themes.
public struct ThemedTooltip: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    private let title: String?
    private let text: String

    public init(_ text: String, title: String? = nil) {
        self.title = title
        self.text = text
    }

    public var body: some View {
        let retro = theme.isRetro
        VStack(alignment: .leading, spacing: 3) {
            if let title {
                Text(title).themedText(.label)
            }
            Text(text).themedText(.tooltip)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background {
            if retro {
                Rectangle().fill(CRTPalette.panel).background(CRTPalette.overlay)
            } else {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.regularMaterial)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: retro ? 0 : 7, style: .continuous)
                .strokeBorder(retro ? brand.accentColor.opacity(0.85) : Color.primary.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(retro ? 0.6 : 0.18), radius: retro ? 8 : 6, y: 3)
        .shadow(color: retro ? brand.accentColor.opacity(0.25) : .clear, radius: 6)
        .accessibilityElement(children: .combine)
    }
}

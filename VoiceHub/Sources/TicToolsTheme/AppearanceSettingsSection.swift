import SwiftUI

/// Settings › Appearance, drop-in: the Theme picker (Standard / Retro CRT),
/// the "Accent colour" picker (App colour / System accent) and the "CRT
/// refresh sweep" switch, in Visualizer's System Settings-style
/// grouped rows (label left, control right, plain-language detail under the
/// label). Reads and writes the shared keys through `@AppStorage`, so it
/// follows the hosting view's `defaultAppStorage`.
///
/// The sweep switch is disabled with a short note when it cannot have an
/// effect — in Standard, and while macOS Reduce Motion is on — and then shows
/// Off, because the sweep IS off (a dimmed "On" read as active; phase-1 open
/// question 4). The stored choice is kept and returns with Retro / motion.
/// The accent picker works the same way: it only acts in Standard (Retro
/// always wears the app's colour), so in Retro it is disabled and shows
/// "App colour"; the stored choice returns with Standard.
/// In Retro the Theme picker is the Retro menu and the switch the pixel
/// switch; in Standard both are the native controls.
/// `extraRows` adds the app's own appearance rows (e.g. Visualizer's "Colour
/// menu-bar icon") under a divider in the same group.
public struct AppearanceSettingsSection<ExtraRows: View>: View {
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme
    @AppStorage(ThemePreferences.sweepDefaultsKey) private var sweepEnabled = ThemePreferences.sweepDefault
    @AppStorage(AccentChoice.defaultsKey) private var accentRaw = AccentChoice.defaultChoice.rawValue
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.ticToolsReduceMotionOverride) private var reduceMotionOverride
    private let extraRows: ExtraRows
    private let hasExtraRows: Bool

    public init(@ViewBuilder extraRows: () -> ExtraRows) {
        self.extraRows = extraRows()
        self.hasExtraRows = true
    }

    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    public var body: some View {
        ThemedSettingsGroup(title: "Appearance") {
            ThemedSettingsControlRow(title: "Theme", detail: theme.detail) {
                ThemedMenuPicker("Theme", selection: $theme,
                                 options: VisualTheme.allCases.map { ($0, $0.title) })
            }
            .zIndex(2)
            Divider()
            ThemedSettingsControlRow(title: "Accent colour", detail: accentDetail) {
                ThemedMenuPicker("Accent colour",
                                 selection: Binding(get: { Self.accentPickerShows(stored: accentRaw, theme: theme) },
                                                    set: { accentRaw = $0.rawValue }),
                                 options: AccentChoice.allCases.map { ($0, $0.title) })
            }
            .disabled(theme.isRetro)
            .zIndex(1)
            Divider()
            ThemedSettingsSwitchRow(
                title: "CRT refresh sweep",
                detail: sweepDetail,
                isOn: Binding(get: { Self.sweepSwitchShowsOn(stored: sweepEnabled, theme: theme, reduceMotion: reduceMotion) },
                              set: { sweepEnabled = $0 }),
                enabled: Self.sweepSwitchEnabled(theme: theme, reduceMotion: reduceMotion)
            )
            if hasExtraRows {
                Divider()
                extraRows
            }
        }
    }

    /// The accent picker shows the stored choice in Standard, where it acts,
    /// and "App colour" in Retro (Retro always wears the app's colour). A
    /// missing or unknown stored value is the app's colour.
    public static func accentPickerShows(stored: String?, theme: VisualTheme) -> AccentChoice {
        theme.isRetro ? .app : AccentChoice(storedValue: stored)
    }

    private var accentDetail: String {
        if theme.isRetro { return "Retro CRT always uses \(brand.name)'s colour." }
        switch AccentChoice(storedValue: accentRaw) {
        case .app: return "Switches, buttons and pickers use \(brand.name)'s colour."
        case .system: return "Follows the accent colour in System Settings › Appearance."
        }
    }

    /// The switch can change something only in Retro with motion allowed.
    public static func sweepSwitchEnabled(theme: VisualTheme, reduceMotion: Bool) -> Bool {
        theme.isRetro && !reduceMotion
    }

    /// The switch shows what the sweep actually does: the stored choice when
    /// it can take effect, otherwise Off (never a dimmed "On").
    public static func sweepSwitchShowsOn(stored: Bool, theme: VisualTheme, reduceMotion: Bool) -> Bool {
        ThemePreferences.effectiveSweep(theme: theme, crtSweepEnabled: stored, reduceMotion: reduceMotion)
    }

    private var sweepDetail: String {
        if reduceMotion { return "Off while Reduce Motion is on in System Settings › Accessibility › Display." }
        if !theme.isRetro { return "Only in the Retro CRT theme." }
        return "A slow scan band drifts down the window, like an old CRT refreshing."
    }
}

public extension AppearanceSettingsSection where ExtraRows == EmptyView {
    init() {
        self.extraRows = EmptyView()
        self.hasExtraRows = false
    }
}

// MARK: - Rows (Visualizer SettingsStyle, #65)

/// A grouped box of rows under a header. Retro: the square raised panel;
/// Standard: a soft rounded surface. Values on unconditional modifiers.
struct ThemedSettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    @Environment(\.visualTheme) private var theme

    var body: some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 8, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .themedText(.heading, standard: .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.top, 2)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            // The rows pad themselves 7–8pt vertically, so the text sits 14pt
            // from the box edge on every side, like `themedCard`.
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(retro ? CRTPalette.panel : Color.primary.opacity(0.04)))
            .overlay(shape.strokeBorder(retro ? CRTPalette.line : Color.primary.opacity(0.08), lineWidth: 1))
        }
    }
}

/// Label (and detail) on the left, any control on the right.
struct ThemedSettingsControlRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            RowLabel(title: title, detail: detail)
            Spacer(minLength: 8)
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
    }
}

/// The one switch row: the whole padded row is the button, the mini switch at
/// the right edge is decoration.
struct ThemedSettingsSwitchRow: View {
    let title: String
    var detail: String?
    let isOn: Binding<Bool>
    var enabled = true

    var body: some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(alignment: .center, spacing: 10) {
                RowLabel(title: title, detail: detail)
                Spacer(minLength: 8)
                Toggle(isOn: .constant(isOn.wrappedValue)) { EmptyView() }
                    .toggleStyle(.themedSwitch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityHint(detail ?? "")
        .accessibilityValue(isOn.wrappedValue ? "On" : "Off")
    }
}

private struct RowLabel: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .themedText(.label)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if let detail, !detail.isEmpty {
                Text(detail)
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

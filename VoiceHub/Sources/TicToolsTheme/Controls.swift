import AppKit
import SwiftUI

// MARK: - Retro controls
//
// Every control here is the real native control in Standard. In Retro there
// is no native-looking leftover: switches, menus, segmented controls, fields,
// sliders and meters are square pixel panels with the accent as the active
// chrome. Two patterns keep identity across a theme switch:
//
// - Pickers, sliders and meters keep the native control IN PLACE in both
//   themes (invisible, disabled and hidden from VoiceOver in Retro, so the
//   layout and its state never change) and draw the Retro control over it
//   (Visualizer round 3, `ThemedMenuPicker`).
// - Leaf styles (switch, text field) pick their body inside the style, like
//   `ThemedButtonStyle`: the value lives in the binding, so nothing is lost.

// MARK: Switch

/// Retro: a square pixel switch — accent track and knob when on, a grey knob
/// on the bare panel when off, and a pixel "I" (on) or "O" (off) in the
/// track's empty side, so the state never rests on colour or knob position
/// alone. Disabled never shows the accent (a disabled switch must not read as
/// active), but on and off stay plain to tell apart: a filled grey track with
/// a light knob and "I", against an empty track with a dim knob and "O".
/// Standard: the native switch.
public struct ThemedToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        ThemedSwitch(configuration: configuration)
    }
}

public extension ToggleStyle where Self == ThemedToggleStyle {
    /// Retro pixel switch; native switch in Standard.
    static var themedSwitch: ThemedToggleStyle { ThemedToggleStyle() }
}

private struct ThemedSwitch: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    let configuration: ToggleStyleConfiguration

    var body: some View {
        if theme.isRetro {
            HStack(spacing: 8) {
                configuration.label
                PixelSwitch(isOn: configuration.isOn, enabled: isEnabled,
                            small: controlSize == .small || controlSize == .mini)
            }
            .contentShape(Rectangle())
            .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
            .focusable(isEnabled)
            .onKeyPress(.space) { configuration.isOn.toggle(); return .handled }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            }
        } else {
            // A real Toggle, so the native switch reads its environment
            // (control size, tint) like any other.
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

/// The switch artwork alone (also used by the settings rows).
struct PixelSwitch: View {
    @Environment(\.ticToolsBrand) private var brand
    let isOn: Bool
    let enabled: Bool
    var small = false

    var body: some View {
        let w: CGFloat = small ? 24 : 30, h: CGFloat = small ? 12 : 16
        let inset: CGFloat = 2, knob = h - 2 * inset
        let accent = brand.accentColor
        let lit = isOn && enabled
        let track: Color = lit ? accent.opacity(0.28) : (isOn ? CRTPalette.dim.opacity(0.38) : CRTPalette.panel)
        let border: Color = lit ? accent : (isOn ? CRTPalette.dim : CRTPalette.controlLine.opacity(enabled ? 1 : 0.7))
        let knobFill: Color = lit ? accent : (isOn ? CRTPalette.muted : CRTPalette.dim.opacity(enabled ? 1 : 0.55))
        let mark: Color = lit ? accent : (isOn ? CRTPalette.muted : CRTPalette.dim.opacity(enabled ? 1 : 0.7))
        ZStack(alignment: isOn ? .trailing : .leading) {
            Rectangle()
                .fill(track)
                .overlay(Rectangle().strokeBorder(border, lineWidth: 1))
            // "I" / "O" in the empty half, centred between the edge and the knob.
            SwitchStateMark(on: isOn, small: small)
                .fill(mark)
                .frame(width: w - knob - 2 * inset, height: h - 2 * inset)
                .frame(maxWidth: .infinity, alignment: isOn ? .leading : .trailing)
                .padding(.horizontal, inset)
            Rectangle()
                .fill(knobFill)
                .overlay(alignment: .top) {
                    // One-pixel highlight on the knob's top edge.
                    Rectangle().fill(Color.white.opacity(lit ? 0.35 : 0.18)).frame(height: 1)
                }
                .frame(width: knob, height: knob)
                .padding(inset)
        }
        .frame(width: w, height: h)
        .shadow(color: lit ? accent.opacity(0.45) : .clear, radius: 3)
        .accessibilityHidden(true)
    }
}

/// The switch's state mark, centred in its rect: a 1×(4|6) pixel bar for on,
/// a (4|5)-pixel square ring for off (macOS's "I" / "O" switch labels).
struct SwitchStateMark: Shape {
    let on: Bool
    let small: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if on {
            let barHeight: CGFloat = small ? 4 : 6
            path.addRect(CGRect(x: (rect.midX - 0.5).rounded(.down), y: (rect.midY - barHeight / 2).rounded(.down),
                                width: 1, height: barHeight))
        } else {
            let side: CGFloat = small ? 4 : 6
            let x = (rect.midX - side / 2).rounded(.down), y = (rect.midY - side / 2).rounded(.down)
            path.addRect(CGRect(x: x, y: y, width: side, height: 1))
            path.addRect(CGRect(x: x, y: y + side - 1, width: side, height: 1))
            path.addRect(CGRect(x: x, y: y + 1, width: 1, height: side - 2))
            path.addRect(CGRect(x: x + side - 1, y: y + 1, width: 1, height: side - 2))
        }
        return path
    }
}

// MARK: Menu picker

/// A menu picker that wears the active skin (Visualizer round 3). Standard
/// draws exactly the native menu picker. Retro keeps that picker in place,
/// invisible, and draws over it a square pixel button (accent pixel chevron —
/// readable on every accent, including yellow) that opens a square panel of
/// choices with an accent hairline and highlighted row.
///
/// Keyboard: Space, Return or Down opens it; Up/Down move; Return or Space
/// chooses; Escape closes; a click elsewhere closes it. VoiceOver reads it as
/// the native pop-up button. Only one is open at a time when several share
/// `openMenu`. A nonactivating child panel escapes ancestor stacking/clipping
/// and opens above the button when the sheet/window has no room below it.
/// A choice retains its value identity even when it cannot be selected.
public struct ThemedMenuChoice<Value: Hashable> {
    public let value: Value
    public let label: String
    public let isEnabled: Bool
    public init(_ value: Value, _ label: String, isEnabled: Bool = true) {
        self.value = value; self.label = label; self.isEnabled = isEnabled
    }
}

public struct ThemedMenuGroup<Value: Hashable> {
    public let title: String
    public let choices: [ThemedMenuChoice<Value>]
    public init(_ title: String, choices: [ThemedMenuChoice<Value>]) {
        self.title = title; self.choices = choices
    }
}

private enum RetroChoiceRow<Value: Hashable> {
    case header(String)
    case choice(ThemedMenuChoice<Value>)
    var choice: ThemedMenuChoice<Value>? {
        if case .choice(let choice) = self { return choice }; return nil
    }
}

private struct RetroRowFrames: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

public struct ThemedMenuPicker<Value: Hashable>: View {
    private let title: String
    @Binding private var selection: Value
    private let options: [ThemedMenuChoice<Value>]
    private let groups: [ThemedMenuGroup<Value>]?
    private var nativeLabelsHidden = true
    private let sharedOpen: Binding<String?>?

    @Environment(\.visualTheme) private var theme
    @State private var nativeWidth: CGFloat = 0
    @State private var localOpen: String?

    public init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)],
                openMenu: Binding<String?>? = nil) {
        self.title = title
        self._selection = selection
        self.options = options.map { ThemedMenuChoice($0.value, $0.label) }
        self.groups = nil
        self.sharedOpen = openMenu
    }

    public init(_ title: String, selection: Binding<Value>, choices: [ThemedMenuChoice<Value>],
                labelsHidden: Bool = true, openMenu: Binding<String?>? = nil) {
        self.title = title; self._selection = selection; self.options = choices
        self.groups = nil; self.nativeLabelsHidden = labelsHidden; self.sharedOpen = openMenu
    }

    public init(_ title: String, selection: Binding<Value>, groups: [ThemedMenuGroup<Value>],
                openMenu: Binding<String?>? = nil) {
        self.title = title; self._selection = selection; self.groups = groups
        self.options = groups.flatMap(\.choices); self.sharedOpen = openMenu
    }

    private var rows: [RetroChoiceRow<Value>] {
        groups.map { $0.flatMap { [.header($0.title)] + $0.choices.map { .choice($0) } } }
            ?? options.map { .choice($0) }
    }

    private var openMenu: Binding<String?> {
        sharedOpen ?? Binding(get: { localOpen }, set: { localOpen = $0 })
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack(alignment: .leading) {
            nativePicker
                .opacity(retro ? 0 : 1)
                .allowsHitTesting(!retro)
                .disabled(retro)
                .accessibilityHidden(retro)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { nativeWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in nativeWidth = width }
                })
            if retro {
                RetroMenuButton(title: title, selection: $selection, rows: rows, openMenu: openMenu,
                                minWidth: nativeWidth)
                    .accessibilityRepresentation { nativePicker }
            }
        }
        .onChange(of: retro) { _, isRetro in
            if !isRetro, openMenu.wrappedValue == title { openMenu.wrappedValue = nil }
        }
    }

    private var nativePicker: some View {
        Picker(title, selection: $selection) {
            if let groups {
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.choices.indices, id: \.self) { row in
                            let choice = group.choices[row]
                            Text(verbatim: choice.label).tag(choice.value).selectionDisabled(!choice.isEnabled)
                        }
                    }
                }
            } else {
                ForEach(options.indices, id: \.self) { index in
                    Text(options[index].label).tag(options[index].value).selectionDisabled(!options[index].isEnabled)
                }
            }
        }
        .modifier(NativePickerLabels(hidden: nativeLabelsHidden))
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel(title)
    }
}

private struct NativePickerLabels: ViewModifier {
    let hidden: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if hidden { content.labelsHidden() } else { content }
    }
}

private struct RetroMenuButton<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let rows: [RetroChoiceRow<Value>]
    @Binding var openMenu: String?
    var minWidth: CGFloat = 0

    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.ticToolsMenuPreviewOpen) private var previewOpen
    @Environment(\.self) private var environment
    @State private var highlighted: Int?
    @State private var hovering = false
    @State private var rowFrames: [Int: CGRect] = [:]
    @State private var buttonFrame: CGRect = .zero

    private var isOpen: Bool { openMenu == title || previewOpen }
    private var selectedIndex: Int? { rows.firstIndex { $0.choice?.value == selection } }
    private var selectedLabel: String { selectedIndex.flatMap { rows[$0].choice?.label } ?? "—" }
    private var selectable: [Int] { rows.indices.filter { rows[$0].choice?.isEnabled == true } }
    private var initialHighlight: Int? {
        selectedIndex.flatMap { selectable.contains($0) ? $0 : nil } ?? selectable.first
    }
    private var small: Bool { controlSize == .small || controlSize == .mini }
    private var font: Font { small ? .caption : .callout }

    var body: some View {
        let accent = brand.accentColor
        Button(action: toggle) {
            HStack(spacing: 8) {
                Text(selectedLabel)
                    .font(font)
                    .foregroundStyle(isEnabled ? Color.primary : CRTPalette.dim)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 0)
                PixelChevron(open: isOpen)
                    .fill(isEnabled ? accent : CRTPalette.dim)
                    .frame(width: 7, height: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, small ? 3 : 4)
            .frame(minWidth: minWidth)
            .background(isOpen ? accent.opacity(0.14) : CRTPalette.panel)
            .overlay(Rectangle().strokeBorder(isOpen || hovering ? accent : CRTPalette.controlLine, lineWidth: 1))
            .shadow(color: accent.opacity(isOpen ? 0.45 : 0), radius: 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 && isEnabled }
        .onKeyPress(.downArrow) {
            if !isOpen { open() }
            return .handled
        }
        .help(title)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { buttonFrame = proxy.frame(in: .global) }
                .onChange(of: proxy.frame(in: .global)) { _, frame in buttonFrame = frame }
        })
        .overlay(alignment: .topLeading) {
            // The headless style-sheet artwork is not an interactive menu.
            if previewOpen {
                panel(accent: accent).offset(y: max(buttonFrame.height, small ? 20 : 24) + 3)
            }
        }
        .background {
            RetroMenuPresentation(isPresented: isOpen && !previewOpen && isEnabled,
                                  content: panel(accent: accent, drawsBorder: false).environment(\.self, environment),
                                  onKey: handleMenuKey, onDismiss: { openMenu = nil },
                                  highlightedRow: highlighted ?? initialHighlight, rowCount: rows.count,
                                  highlightedRect: (highlighted ?? initialHighlight).flatMap { rowFrames[$0] })
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled, openMenu == title { openMenu = nil }
        }
        .onChange(of: isOpen) { _, opened in
            if opened { highlighted = initialHighlight }
        }
        .onDisappear { if openMenu == title { openMenu = nil } }
    }

    private func panel(accent: Color, drawsBorder: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                row(index, accent: accent)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: RetroRowFrames.self,
                            value: [index: proxy.frame(in: .named("retro-menu-rows"))])
                    })
            }
        }
        .padding(.vertical, 3)
        .coordinateSpace(name: "retro-menu-rows")
        .onPreferenceChange(RetroRowFrames.self) { rowFrames = $0 }
        .frame(minWidth: max(buttonFrame.width, minWidth), alignment: .leading)
        .fixedSize()
        .background(CRTPalette.panel)
        .background(CRTPalette.overlay)
        .overlay(Rectangle().strokeBorder(drawsBorder ? accent.opacity(0.85) : .clear, lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
        .shadow(color: accent.opacity(0.25), radius: 6)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func row(_ index: Int, accent: Color) -> some View {
        switch rows[index] {
        case .header(let title):
            Text(verbatim: title)
                .themedText(.heading)
                .foregroundStyle(CRTPalette.dim)
                .padding(.horizontal, 8).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .choice(let choice):
                let chosen = index == selectedIndex
                let lit = index == (highlighted ?? (previewOpen ? min(1, rows.count - 1) : nil))
                HStack(spacing: 7) {
                    PixelMarker()
                        .fill(accent)
                        .frame(width: 4, height: 7)
                        .opacity(chosen ? 1 : 0)
                    Text(choice.label)
                        .font(font)
                        .foregroundStyle(!choice.isEnabled ? CRTPalette.dim : lit || chosen ? Color.primary : CRTPalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8)
                .padding(.trailing, 14)
                .padding(.vertical, 4)
                .background(lit ? accent.opacity(0.22) : Color.clear)
                .overlay(alignment: .leading) {
                    Rectangle().fill(accent).frame(width: 2).opacity(lit ? 1 : 0)
                }
                .contentShape(Rectangle())
                .onHover { inside in if inside && choice.isEnabled { highlighted = index } }
                .onTapGesture { choose(index) }
        }
    }

    private func toggle() {
        if isOpen { openMenu = nil } else { open() }
    }

    private func handleMenuKey(_ key: UInt16) -> Bool {
        guard isEnabled else { return false }
        switch key {
        case 125: move(1)
        case 126: move(-1)
        case 36, 76, 49: if let index = highlighted ?? initialHighlight { choose(index) }
        case 53: openMenu = nil
        default: return false
        }
        return true
    }

    private func open() {
        guard isEnabled, !rows.isEmpty else { return }
        highlighted = initialHighlight
        openMenu = title
    }

    private func move(_ step: Int) {
        guard !selectable.isEmpty else { return }
        let start = (highlighted ?? initialHighlight).flatMap { selectable.firstIndex(of: $0) } ?? 0
        highlighted = selectable[min(selectable.count - 1, max(0, start + step))]
    }

    private func choose(_ index: Int) {
        guard isEnabled, rows.indices.contains(index), let choice = rows[index].choice,
              choice.isEnabled else { return }
        selection = choice.value
        openMenu = nil
    }
}

/// A down (closed) or up (open) chevron of square pixels, 7 wide, 4 high.
struct PixelChevron: Shape {
    var open = false
    /// Points right instead (a collapsed disclosure).
    var right = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if right {
            let unit = rect.height / 7
            for column in 0..<4 {
                let inset = CGFloat(column) * unit
                path.addRect(CGRect(x: rect.minX + inset, y: rect.minY + inset, width: unit,
                                    height: rect.height - 2 * inset))
            }
            return path
        }
        let unit = rect.width / 7
        for row in 0..<4 {
            let y = open ? rect.minY + CGFloat(3 - row) * unit : rect.minY + CGFloat(row) * unit
            path.addRect(CGRect(x: rect.minX + CGFloat(row) * unit, y: y, width: CGFloat(7 - 2 * row) * unit,
                                height: unit))
        }
        return path
    }
}

/// The chosen row's pixel arrow: a 4×7 right-pointing triangle.
struct PixelMarker: Shape {
    func path(in rect: CGRect) -> Path { PixelChevron(right: true).path(in: rect) }
}

// MARK: Segmented control

/// A segmented picker that wears the active skin. Standard: the native
/// segmented control. Retro: square pixel segments on the panel, hairline
/// dividers, the chosen segment lit in the accent with a pixel underline.
/// Left/Right move the choice when focused; VoiceOver reads the native control.
public struct ThemedSegmentedPicker<Value: Hashable>: View {
    private let title: String
    @Binding private var selection: Value
    private let options: [(value: Value, label: String)]

    @Environment(\.visualTheme) private var theme
    @State private var nativeWidth: CGFloat = 0

    public init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)]) {
        self.title = title
        self._selection = selection
        self.options = options
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack(alignment: .leading) {
            nativePicker
                .opacity(retro ? 0 : 1)
                .allowsHitTesting(!retro)
                .disabled(retro)
                .accessibilityHidden(retro)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { nativeWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in nativeWidth = width }
                })
            if retro {
                RetroSegments(selection: $selection, options: options, minWidth: nativeWidth)
                    .accessibilityRepresentation { nativePicker }
            }
        }
    }

    private var nativePicker: some View {
        Picker(title, selection: $selection) {
            ForEach(options.indices, id: \.self) { index in
                Text(options[index].label).tag(options[index].value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(title)
    }
}

private struct RetroSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    var minWidth: CGFloat = 0

    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlSize) private var controlSize
    @State private var hovered: Int?

    private var selectedIndex: Int? { options.firstIndex { $0.value == selection } }

    var body: some View {
        let accent = brand.accentColor
        let small = controlSize == .small || controlSize == .mini
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let chosen = index == selectedIndex
                Button {
                    selection = options[index].value
                } label: {
                    Text(options[index].label)
                        .font(small ? .caption : .callout)
                        .foregroundStyle(chosen ? Color.primary : CRTPalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .padding(.vertical, small ? 3 : 4)
                        .frame(maxWidth: .infinity)
                        .background(chosen ? accent.opacity(0.24) : (hovered == index ? accent.opacity(0.08) : Color.clear))
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(accent).frame(height: 2).opacity(chosen ? 1 : 0)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in hovered = inside ? index : (hovered == index ? nil : hovered) }
                if index < options.count - 1 {
                    Rectangle().fill(CRTPalette.controlLine).frame(width: 1)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: minWidth)
        .background(CRTPalette.panel)
        .overlay(Rectangle().strokeBorder(CRTPalette.controlLine, lineWidth: 1))
        .fixedSize()
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
    }

    private func step(_ delta: Int) {
        guard !options.isEmpty else { return }
        let next = min(options.count - 1, max(0, (selectedIndex ?? 0) + delta))
        selection = options[next].value
    }
}

// MARK: Text field

/// Retro: a square field on the panel with the control hairline, monospaced
/// text, and the accent hairline + glow while it has focus. Disabled
/// (read-only) keeps its text readable — `muted` on the bare floor with a
/// dotted hairline, never faded out — and shows no accent. Standard: the
/// native rounded-border field. The text lives in the binding; a theme switch
/// keeps it (only keyboard focus may drop, and themes switch in Settings).
public struct ThemedTextFieldStyle: @preconcurrency TextFieldStyle {
    public init() {}

    @MainActor public func _body(configuration: TextField<Self._Label>) -> some View {
        ThemedTextFieldBody(field: configuration)
    }
}

public extension TextFieldStyle where Self == ThemedTextFieldStyle {
    /// Retro square CRT field; native rounded-border field in Standard.
    static var themed: ThemedTextFieldStyle { ThemedTextFieldStyle() }
}

private struct ThemedTextFieldBody: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.ticToolsFieldPreviewFocused) private var previewFocused
    @FocusState private var focused: Bool
    let field: TextField<ThemedTextFieldStyle._Label>

    var body: some View {
        if theme.isRetro {
            let lit = (focused || previewFocused) && isEnabled
            field
                .textFieldStyle(.plain)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(isEnabled ? Color.primary : CRTPalette.muted)
                .focused($focused)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(isEnabled ? CRTPalette.panel : Color.clear)
                .overlay(Rectangle().strokeBorder(lit ? brand.accentColor : CRTPalette.controlLine,
                                                  style: StrokeStyle(lineWidth: 1, dash: isEnabled ? [] : [2, 2])))
                .shadow(color: lit ? brand.accentColor.opacity(0.4) : .clear, radius: 4)
        } else {
            field.textFieldStyle(.roundedBorder)
        }
    }
}

// MARK: Slider

/// Standard: the native slider. Retro: a block-segment track (the meters'
/// 3pt-lit / 1pt-gap blocks) lit in the accent up to a square thumb.
public struct ThemedSlider: View {
    private let title: String
    @Binding private var value: Double
    private let range: ClosedRange<Double>

    @Environment(\.visualTheme) private var theme

    public init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double> = 0...1) {
        self.title = title
        self._value = value
        self.range = range
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack {
            native
                .opacity(retro ? 0 : 1)
                .allowsHitTesting(!retro)
                .disabled(retro)
                .accessibilityHidden(retro)
            if retro {
                RetroSlider(value: $value, range: range)
                    .accessibilityRepresentation { native }
            }
        }
    }

    private var native: some View {
        Slider(value: $value, in: range) { Text(title) }.labelsHidden()
    }
}

private struct RetroSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let accent = isEnabled ? brand.accentColor : CRTPalette.dim
        GeometryReader { proxy in
            let span = range.upperBound - range.lowerBound
            let fraction = span > 0 ? min(max((value - range.lowerBound) / span, 0), 1) : 0
            let thumbWidth: CGFloat = 6
            let travel = max(proxy.size.width - thumbWidth, 1)
            let thumbX = (travel * fraction).rounded()
            ZStack(alignment: .leading) {
                BlockMeterShape(gapsOnly: false)
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 6)
                BlockMeterShape(gapsOnly: false)
                    .fill(accent)
                    .frame(width: thumbX + thumbWidth / 2, height: 6)
                    .shadow(color: accent.opacity(0.6), radius: 3)
                Rectangle()
                    .fill(CRTPalette.overlay)
                    .overlay(Rectangle().strokeBorder(accent, lineWidth: 1))
                    .overlay(Rectangle().fill(accent).frame(width: 2, height: 6))
                    .frame(width: thumbWidth, height: 14)
                    .offset(x: thumbX)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard isEnabled else { return }
                let f = min(max((drag.location.x - thumbWidth / 2) / travel, 0), 1)
                value = range.lowerBound + span * Double(f)
            })
        }
        .frame(height: 16)
        .focusable(isEnabled)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { nudge(-1); return .handled }
        .onKeyPress(.rightArrow) { nudge(1); return .handled }
    }

    private func nudge(_ direction: Double) {
        let step = (range.upperBound - range.lowerBound) / 20
        value = min(max(value + direction * step, range.lowerBound), range.upperBound)
    }
}

// MARK: Meter / progress

/// Block segments: 3pt lit, 1pt dark, across the rect (the web skin's block
/// meters, Visualizer s127).
struct BlockMeterShape: Shape {
    var gapsOnly = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX
        while x < rect.maxX {
            path.addRect(CGRect(x: x, y: rect.minY, width: min(3, rect.maxX - x), height: rect.height))
            x += 4
        }
        return path
    }
}

/// A progress / level bar. Standard: the native `ProgressView`, untouched.
/// Retro: hides it (it keeps its slot and accessibility value) under square
/// block segments in `tint` with a soft bloom in the same colour. `tint`
/// defaults to the accent; pass a `StatusTone` colour for a severity meter
/// (a meter's colour is its channel, never swapped for the accent).
public struct ThemedMeter: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlActiveState) private var controlActiveState
    private let value: Double
    private let tint: Color?

    public init(value: Double, tint: Color? = nil) {
        self.value = value
        self.tint = tint
    }

    public var body: some View {
        let retro = theme.isRetro
        let color = tint ?? (retro ? brand.accentColor : Color.accentColor)
        ProgressView(value: min(max(value, 0), 1))
            .modifier(OptionalTint(color: tint))
            .opacity(retro ? 0 : 1)
            .overlay {
                if retro {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.secondary.opacity(0.2))
                            BlockMeterShape()
                                .fill(color)
                                .frame(width: proxy.size.width * CGFloat(min(max(value, 0), 1)))
                                .shadow(color: color.opacity(0.7), radius: 3)
                        }
                    }
                    .frame(height: 5)
                }
            }
    }
}

/// `.tint(color)` only when there is one: `.tint(nil)` would drop the
/// root's tint (the app's colour) for the system accent. `color` is fixed
/// per call site, so the branch never flips at run time.
struct OptionalTint: ViewModifier {
    let color: Color?

    func body(content: Content) -> some View {
        if let color { content.tint(color) } else { content }
    }
}

// MARK: - Render hooks

private struct MenuPreviewOpenKey: EnvironmentKey { static let defaultValue = false }
private struct FieldPreviewFocusedKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Render hook: draws every Retro menu picker below it open (the style
    /// sheet), with the second row highlighted.
    @_spi(Rendering) public var ticToolsMenuPreviewOpen: Bool {
        get { self[MenuPreviewOpenKey.self] }
        set { self[MenuPreviewOpenKey.self] = newValue }
    }

    /// Render hook: draws every Retro themed text field below it focused.
    @_spi(Rendering) public var ticToolsFieldPreviewFocused: Bool {
        get { self[FieldPreviewFocusedKey.self] }
        set { self[FieldPreviewFocusedKey.self] = newValue }
    }
}

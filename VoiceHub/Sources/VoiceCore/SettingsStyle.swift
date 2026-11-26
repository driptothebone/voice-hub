import AppKit
import SwiftUI
import TicToolsTheme

// Settings building blocks in the kit's grouped-row style (the same shape as
// the kit's `AppearanceSettingsSection`: a pixel heading over a square panel
// in Retro / a soft rounded box in Standard, rows with the label left and the
// control right, hairlines between rows, the footer as a caption below).

/// One settings group: heading, the rows in a panel, an optional footer.
struct SettingsGroup<Rows: View, Footer: View>: View {
    let title: LocalizedStringKey
    let rows: Rows
    let footer: Footer

    init(_ title: LocalizedStringKey, @ViewBuilder rows: () -> Rows, @ViewBuilder footer: () -> Footer) {
        self.title = title
        self.rows = rows()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .themedText(.heading, standard: .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.top, 2)
                .accessibilityAddTraits(.isHeader)
            _VariadicView.Tree(DividedRows()) { rows }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .themedCard(padding: 0, brackets: false)
            footer
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
        }
    }
}

extension SettingsGroup where Footer == EmptyView {
    init(_ title: LocalizedStringKey, @ViewBuilder rows: () -> Rows) {
        self.init(title, rows: rows, footer: { EmptyView() })
    }
}

/// Lays the group's rows out with a hairline between each pair.
private struct DividedRows: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                if child.id != children.first?.id { Divider() }
                child
            }
        }
    }
}

/// The left side of a row: the title (label role) and an optional detail
/// line (caption role, or a status line in its tone).
struct SettingsRowLabel: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: Text
    var detail: Text?
    var detailTone: StatusTone?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            title
                .themedText(.label)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if let detail {
                Group {
                    if let detailTone {
                        StatusLine(detailTone, detail)
                    } else {
                        detail
                    }
                }
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Label (and detail) left, any control right.
struct SettingsRow<Control: View>: View {
    let label: SettingsRowLabel
    let control: Control

    init(_ title: Text, detail: Text? = nil, detailTone: StatusTone? = nil, @ViewBuilder control: () -> Control) {
        self.label = SettingsRowLabel(title: title, detail: detail, detailTone: detailTone)
        self.control = control()
    }

    init(_ title: LocalizedStringKey, detail: Text? = nil, detailTone: StatusTone? = nil,
         @ViewBuilder control: () -> Control) {
        self.init(Text(title), detail: detail, detailTone: detailTone, control: control)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                label.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                control.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                label
                control
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
    }
}

/// A switch row: the kit's pixel switch in Retro, the native mini switch in
/// Standard, at the row's right edge. The label is the toggle's own label, so
/// VoiceOver reads the row as one switch.
struct SettingsToggleRow: View {
    let label: SettingsRowLabel
    let isOn: Binding<Bool>

    init(_ title: Text, detail: Text? = nil, detailTone: StatusTone? = nil, isOn: Binding<Bool>) {
        self.label = SettingsRowLabel(title: title, detail: detail, detailTone: detailTone)
        self.isOn = isOn
    }

    init(_ title: LocalizedStringKey, detail: Text? = nil, detailTone: StatusTone? = nil, isOn: Binding<Bool>) {
        self.init(Text(title), detail: detail, detailTone: detailTone, isOn: isOn)
    }

    var body: some View {
        Toggle(isOn: isOn) {
            label.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.themedSwitch)
        .controlSize(.mini)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }
}

/// Voice catalog grouping and value identity remain app-owned; presentation is
/// shared by both themes, including the native accessibility representation.
struct GroupedMenuPicker<Value: Hashable>: View {
    struct OptionGroup: Identifiable {
        let name: String
        let options: [(value: Value, label: String)]
        var id: String { name }
    }

    let title: String
    @Binding var selection: Value
    let groups: [OptionGroup]

    var body: some View {
        ThemedMenuPicker(title, selection: $selection, groups: groups.map { group in
            ThemedMenuGroup(group.name, choices: group.options.map {
                ThemedMenuChoice($0.value, $0.label)
            })
        })
    }
}

import SwiftUI
import TicToolsTheme

// Retro's "Recent" transcripts list (owner spec 2026-10-05): a CRT panel in
// the window instead of the native menu, which looked out of place in Retro.
// Same entries and action as the menu Standard keeps (relative time +
// snippet; choosing one copies it). Drawn by VoicePopover above everything,
// anchored to the Recent button, so the STT card never clips it.

/// The Recent button's bounds while its panel is open (absent when closed),
/// and the popover header's, which the panel never covers (title and gear
/// stay whole).
struct RecentPanelAnchorKey: PreferenceKey {
    enum Role: Hashable { case button, ceiling }
    static let defaultValue: [Role: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Role: Anchor<CGRect>], nextValue: () -> [Role: Anchor<CGRect>]) {
        value.merge(nextValue()) { current, _ in current }
    }
}

/// Where the panel goes: below the button when it fits, otherwise above it
/// (the button sits low in the popover), its trailing edge on the cards'
/// trailing edge (`inset` from the window's), never past the window's edges.
/// Nothing goes above `ceiling` (the header's bottom). Taller lists scroll
/// inside `height`.
struct RecentPanelPlacement: Equatable {
    static let rowHeight: CGFloat = 22
    static let padding: CGFloat = 3
    static let gap: CGFloat = 4
    static let margin: CGFloat = 8
    static let preferredWidth: CGFloat = 408
    static let desktopHeightLimit = naturalHeight(rows: 7)

    let frame: CGRect
    let opensUpward: Bool

    /// Rows, their top and bottom padding, and the 1pt hairline each side.
    static func naturalHeight(rows: Int) -> CGFloat { CGFloat(rows) * rowHeight + 2 * padding + 2 }

    static func place(button: CGRect, container: CGSize, rows: Int, inset: CGFloat = 16,
                      ceiling: CGFloat = 0, heightLimit: CGFloat? = nil) -> Self {
        let natural = min(naturalHeight(rows: rows), heightLimit ?? .infinity)
        let width = min(preferredWidth, container.width - 2 * margin)
        let trailing = max(button.maxX, container.width - inset)
        let x = min(max(margin, trailing - width), container.width - margin - width)
        let below = container.height - margin - (button.maxY + gap)
        let above = button.minY - gap - max(margin, ceiling + gap)
        if natural <= below || below >= above {
            let height = max(rowHeight, min(natural, below))
            return Self(frame: CGRect(x: x, y: button.maxY + gap, width: width, height: height), opensUpward: false)
        }
        let height = max(rowHeight, min(natural, above))
        return Self(frame: CGRect(x: x, y: button.minY - gap - height, width: width, height: height), opensUpward: true)
    }
}

/// The open list: square panel on the CRT floor, accent hairline, the
/// highlighted row lit in the accent (the kit's menu-panel look).
/// Keyboard: Up/Down move, Return or Space copies, Escape closes.
struct RecentTranscriptsPanel: View {
    let entries: [TranscriptEntry]
    /// Rendering only: the row drawn highlighted.
    var previewHighlight: Int? = nil
    /// More rows than fit: the bottom edge fades to say the list scrolls.
    var overflows = false
    /// The desktop used to show provenance in its inline history card.
    var showsOrigin = false
    let relativeTime: (Date) -> String
    let choose: (TranscriptEntry) -> Void
    let close: () -> Void

    @Environment(\.ticToolsBrand) private var brand
    @State private var highlighted: Int?
    @FocusState private var focused: Bool

    var body: some View {
        let accent = brand.accentColor
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        row(entry, lit: index == (highlighted ?? previewHighlight), accent: accent)
                            .id(index)
                            .onHover { inside in if inside { highlighted = index } }
                            .onTapGesture { choose(entry) }
                    }
                }
                .padding(.vertical, RecentPanelPlacement.padding)
            }
            .scrollIndicators(.automatic)
            .onChange(of: highlighted) { _, index in
                if let index { proxy.scrollTo(index) }
            }
        }
        .overlay(alignment: .bottom) {
            if overflows {
                LinearGradient(colors: [RetroTitlePixels.floor.color.opacity(0), RetroTitlePixels.floor.color],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 10)
                    .allowsHitTesting(false)
            }
        }
        // Rows clip inside the hairline, never across it.
        .padding(1)
        .background(CRTPalette.panel)
        .background(CRTPalette.overlay)
        .overlay(Rectangle().strokeBorder(accent.opacity(0.85), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
        .shadow(color: accent.opacity(0.25), radius: 6)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { chooseHighlighted(); return .handled }
        .onKeyPress(.space) { chooseHighlighted(); return .handled }
        .onKeyPress(.escape) { close(); return .handled }
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Recent"))
    }

    private func row(_ entry: TranscriptEntry, lit: Bool, accent: Color) -> some View {
        let time = relativeTime(entry.date)
        let caption = showsOrigin ? entry.caption(time: time) : time
        return HStack(spacing: 10) {
            Text(verbatim: caption)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(lit ? CRTPalette.muted : CRTPalette.dim)
                .lineLimit(1)
                .frame(width: showsOrigin ? 164 : 64, alignment: .leading)
            Text(verbatim: entry.preview)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(lit ? Color.primary : CRTPalette.muted)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .frame(height: RecentPanelPlacement.rowHeight)
        .background(lit ? accent.opacity(0.22) : Color.clear)
        .overlay(alignment: .leading) {
            Rectangle().fill(accent).frame(width: 2).opacity(lit ? 1 : 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(caption), \(entry.preview)"))
        .accessibilityHint(Text("Copy an earlier transcription"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(entry) }
    }

    private func move(_ step: Int) {
        guard !entries.isEmpty else { return }
        let start = highlighted ?? (step > 0 ? -1 : entries.count)
        highlighted = min(entries.count - 1, max(0, start + step))
    }

    private func chooseHighlighted() {
        // Nothing highlighted yet: the newest, as the first row.
        let index = highlighted ?? 0
        guard entries.indices.contains(index) else { return }
        choose(entries[index])
    }
}

import SwiftUI
import AppKit
import EkranCore

// MARK: - Metrics & palette

/// Layout constants shared by every part of the popover.
enum MenuMetrics {
    static let width: CGFloat = 380
    static let horizontalPadding: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let cardCornerRadius: CGFloat = 10
    static let sectionSpacing: CGFloat = 14
    /// Width of the leading icon column used by control rows (keeps sliders aligned across rows).
    static let iconColumn: CGFloat = 18
    /// Width of the trailing value column (percentages) used by control rows.
    static let valueColumn: CGFloat = 40
    /// Space taken by the fixed header + footer; subtracted from the maximum popover height.
    static let chromeHeight: CGFloat = 104
    static let minimumScrollHeight: CGFloat = 160
    /// Fraction of the screen's visible height the popover may use.
    static let maximumScreenFraction: CGFloat = 0.8
}

enum MenuPalette {
    /// Amber used for the XDR / HDR boost range.
    static let xdr = Color(red: 1.0, green: 0.72, blue: 0.18)
    static let xdrHot = Color(red: 1.0, green: 0.48, blue: 0.10)
    /// Text tint for XDR values (system orange adapts to light/dark mode and keeps contrast).
    static let xdrText = Color.orange
    static let track = Color.primary.opacity(0.10)
    static let hover = Color.primary.opacity(0.07)
    static let subtle = Color.primary.opacity(0.06)
    static let hairline = Color.primary.opacity(0.07)
}

// MARK: - SF Symbols

/// Resolves SF Symbol names with a fallback: symbols were added over several macOS releases and the
/// deployment target (macOS 14) may lack some of them.
enum MenuSymbol {
    private static var availability: [String: Bool] = [:]

    static func named(_ name: String, fallback: String) -> String {
        if let known = availability[name] { return known ? name : fallback }
        let exists = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        availability[name] = exists
        return exists ? name : fallback
    }

    static var xdr: String { named("light.max", fallback: "sun.max.fill") }
    static var hdr: String { named("sparkles.tv", fallback: "tv") }
    static var hiDPI: String { named("character.magnify", fallback: "textformat.size") }
    static var refreshRate: String { named("gauge.with.dots.needle.67percent", fallback: "speedometer") }
    static var largerText: String { named("textformat.size.larger", fallback: "textformat.size") }
    static var smallerText: String { named("textformat.size.smaller", fallback: "textformat.size") }
    static var inputSource: String { named("cable.connector.horizontal", fallback: "arrow.left.arrow.right") }
    static var stream: String { named("rectangle.portrait.on.rectangle.portrait.angled", fallback: "rectangle.on.rectangle") }
}

// MARK: - Card

/// Rounded container used for every block of content in the popover.
struct MenuCard<Content: View>: View {
    var spacing: CGFloat = 10
    var padding: CGFloat = MenuMetrics.cardPadding
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(.quaternary.opacity(0.5))
        }
        .overlay {
            shape.strokeBorder(MenuPalette.hairline, lineWidth: 0.5)
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: MenuMetrics.cardCornerRadius, style: .continuous)
    }
}

// MARK: - Section header

/// Small uppercase section title with an optional trailing accessory (buttons, menus).
struct SectionHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            // Uppercased with a fixed English locale: the UI is English, and locale-aware casing would
            // turn "Displays" into "DİSPLAYS" on Turkish systems.
            Text(title.uppercased(with: MenuFormat.uiLocale))
                .font(.caption.weight(.semibold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            accessory
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 20)
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(_ title: String) {
        self.init(title: title) { EmptyView() }
    }
}

// MARK: - Badge

/// Compact capsule label ("Main", "HDR", "HiDPI"…).
struct Badge: View {
    let text: String
    var tint: Color = .secondary
    var filled: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .foregroundStyle(filled ? Color.white : tint)
            .background {
                Capsule(style: .continuous)
                    .fill(filled ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.16)))
            }
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }
}

// MARK: - Hover highlight

/// Subtle rounded highlight behind a row while the pointer is over it.
struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 7
    var horizontalInset: CGFloat = 6
    var verticalInset: CGFloat = 2
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(MenuPalette.hover)
                    .opacity(isHovering ? 1 : 0)
                    .padding(.horizontal, -horizontalInset)
                    .padding(.vertical, -verticalInset)
            }
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = 7, horizontalInset: CGFloat = 6, verticalInset: CGFloat = 2) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius, horizontalInset: horizontalInset, verticalInset: verticalInset))
    }
}

// MARK: - Buttons

/// Round icon-only button with a hover background (header actions, row accessories).
struct IconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 26
    var symbolSize: CGFloat = 12.5
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .medium))
                .foregroundStyle(isHovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: size, height: size)
                .background {
                    Circle().fill(MenuPalette.hover).opacity(isHovering ? 1 : 0)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

/// Small capsule button. `prominent` fills it with the accent color (primary action of a row).
struct PillButtonStyle: ButtonStyle {
    var prominent = false
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, prominent: prominent, tint: tint)
    }

    private struct PillButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let tint: Color
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .background {
                    Capsule(style: .continuous).fill(fill)
                }
                .contentShape(Capsule(style: .continuous))
                .opacity(isEnabled ? 1 : 0.45)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .onHover { isHovering = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovering)
        }

        private var fill: Color {
            if prominent {
                return tint.opacity(configuration.isPressed ? 0.78 : (isHovering ? 0.9 : 1))
            }
            return Color.primary.opacity(configuration.isPressed ? 0.17 : (isHovering ? 0.12 : 0.08))
        }
    }
}

// MARK: - Labels

/// Fixed-width trailing value label used by slider rows ("72%").
struct ValueLabel: View {
    let text: String
    var tint: Color?

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .lineLimit(1)
            .frame(width: MenuMetrics.valueColumn, alignment: .trailing)
    }
}

/// Leading icon of a control row, sized to the shared icon column.
struct RowIcon: View {
    let symbol: String
    var tint: Color?

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .frame(width: MenuMetrics.iconColumn)
    }
}

/// Muted explanatory text for empty states.
struct EmptyHint: View {
    let symbol: String
    let title: String
    var message: String?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(.tertiary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Notice banner

/// Tinted banner with an icon, a message and an optional action (permissions, toasts).
struct NoticeBanner<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let message: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 20)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: MenuMetrics.cardCornerRadius, style: .continuous)
                .fill(tint.opacity(0.12))
        }
        .overlay {
            RoundedRectangle(cornerRadius: MenuMetrics.cardCornerRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
        }
    }
}

// MARK: - Flow layout

/// Lays subviews out left to right and wraps onto new lines when the width runs out
/// (display name + badges, preset chips). Items in a line are vertically centered.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat?, subviews: Subviews) -> [Row] {
        let maxWidth = width ?? .infinity
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            size.width = min(size.width, maxWidth)
            if !row.items.isEmpty && row.width + spacing + size.width > maxWidth {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append((index, size))
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: - Formatting

enum MenuFormat {
    /// Locale used for casing and formatting. The UI is English-only, so formatting follows English
    /// rules regardless of the system region (avoids mixed-language strings).
    static let uiLocale = Locale(identifier: "en_US")

    /// "72%" (unified levels above 1 read as "150%").
    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    /// "2560 × 1440 · 120 Hz" (refresh omitted when unknown).
    static func modeSummary(_ mode: DisplayMode, includeHiDPI: Bool = false) -> String {
        var text = mode.resolutionLabel
        if includeHiDPI && mode.isHiDPI { text += " HiDPI" }
        if mode.refreshRate > 0 { text += " · \(mode.refreshLabel)" }
        return text
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        formatter.locale = uiLocale
        return formatter
    }()

    /// "5 minutes ago" ("just now" for the first minute).
    static func relative(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return "just now" }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

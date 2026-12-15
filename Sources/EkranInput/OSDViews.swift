import SwiftUI
import EkranCore

// MARK: - Content model

/// What one HUD panel currently shows.
enum OSDContent: Equatable {
    case empty
    case level(OSDLevelContent)
    case message(OSDMessageContent)

    var isLevel: Bool {
        if case .level = self { return true }
        return false
    }
}

/// A brightness / volume / contrast / XDR level.
struct OSDLevelContent: Equatable {
    enum Style: Equatable {
        case standard
        case xdr
        case muted
    }

    var symbol: String
    /// Track fill 0...1.
    var fraction: Double
    var valueText: String
    var style: Style
    var accessibilityLabel: String
}

/// An icon + multi-line text message (errors, info).
struct OSDMessageContent: Equatable {
    var symbol: String?
    var text: String
}

/// Observable state behind one HUD panel — updated in place so repeated key presses animate smoothly.
final class OSDViewModel: ObservableObject {
    @Published var content: OSDContent = .empty
    @Published var scale: CGFloat = 1
    @Published var cornerRadius: CGFloat = 32
}

enum OSDMetrics {
    static let levelSize = CGSize(width: 300, height: 64)
    static let messageMaxWidth: CGFloat = 460
    static let messageMinWidth: CGFloat = 180
    static let messageMinHeight: CGFloat = 64
    static let messageMaxCornerRadius: CGFloat = 26
    static let scaleRange: ClosedRange<Double> = 0.5...2.5
}

enum OSDPalette {
    static let goldLight = Color(red: 1.0, green: 0.84, blue: 0.40)
    static let gold = Color(red: 1.0, green: 0.69, blue: 0.18)
    static let amber = Color(red: 0.98, green: 0.52, blue: 0.08)

    static var goldGradient: LinearGradient {
        LinearGradient(colors: [goldLight, gold, amber], startPoint: .leading, endPoint: .trailing)
    }
}

// MARK: - Content builder

enum OSDContentBuilder {
    /// Builds the level HUD content for `kind` at `value` (0...1; for .xdr: 0...1 of the boost range).
    static func level(_ kind: OSDKind, value: Double, maxXDRBoost: Double) -> OSDLevelContent {
        let percent = Int((value * 100).rounded())
        switch kind {
        case .brightness:
            return OSDLevelContent(symbol: value < 0.5 ? "sun.min.fill" : "sun.max.fill",
                                   fraction: value, valueText: "\(percent)%", style: .standard,
                                   accessibilityLabel: "Brightness \(percent)%")
        case .xdr:
            // Show the actual extra brightness: value spans 1x ... maxXDRBoost.
            let boost = maxXDRBoost > 1.01 ? value * (maxXDRBoost - 1) * 100 : value * 100
            let text = "+\(Int(boost.rounded()))%"
            return OSDLevelContent(symbol: "sun.max.fill", fraction: value, valueText: text, style: .xdr,
                                   accessibilityLabel: "XDR brightness \(text)")
        case .contrast:
            return OSDLevelContent(symbol: kind.symbolName, fraction: value, valueText: "\(percent)%", style: .standard,
                                   accessibilityLabel: "Contrast \(percent)%")
        case .volume:
            let symbol: String
            switch value {
            case ..<0.005: symbol = "speaker.fill"
            case ..<0.34: symbol = "speaker.wave.1.fill"
            case ..<0.67: symbol = "speaker.wave.2.fill"
            default: symbol = "speaker.wave.3.fill"
            }
            return OSDLevelContent(symbol: symbol, fraction: value, valueText: "\(percent)%", style: .standard,
                                   accessibilityLabel: "Volume \(percent)%")
        case .muted:
            return OSDLevelContent(symbol: kind.symbolName, fraction: 0, valueText: "Muted", style: .muted,
                                   accessibilityLabel: "Sound muted")
        case .custom(let symbol):
            return OSDLevelContent(symbol: symbol, fraction: value, valueText: "\(percent)%", style: .standard,
                                   accessibilityLabel: "\(percent)%")
        }
    }
}

// MARK: - Views

/// Root view of a HUD panel (hosted on top of a rounded NSVisualEffectView).
struct OSDRootView: View {
    @ObservedObject var model: OSDViewModel

    var body: some View {
        ZStack {
            switch model.content {
            case .empty:
                Color.clear
            case .level(let content):
                OSDLevelView(content: content, scale: model.scale)
            case .message(let content):
                OSDMessageView(content: content, scale: model.scale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            // Hairline edge that keeps the glass readable on any background.
            RoundedRectangle(cornerRadius: model.cornerRadius, style: .circular)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }
}

/// Compact horizontal level HUD: icon · track · value.
struct OSDLevelView: View {
    let content: OSDLevelContent
    let scale: CGFloat

    var body: some View {
        HStack(spacing: 14 * scale) {
            Image(systemName: content.symbol)
                .font(.system(size: 21 * scale, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconStyle)
                .frame(width: 30 * scale, height: 30 * scale)
                .contentTransition(.symbolEffect(.replace))
                .shadow(color: content.style == .xdr ? OSDPalette.gold.opacity(0.5) : .clear, radius: 6 * scale)

            VStack(alignment: .leading, spacing: 5 * scale) {
                if content.style == .xdr {
                    Text("XDR")
                        .font(.system(size: 9.5 * scale, weight: .heavy, design: .rounded))
                        .tracking(1.4 * scale)
                        .foregroundStyle(OSDPalette.goldGradient)
                        .transition(.opacity)
                }
                OSDTrack(fraction: content.fraction, style: content.style, scale: scale)
                    .frame(height: 6 * scale)
            }

            Text(content.valueText)
                .font(.system(size: 13 * scale, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueStyle)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
                .frame(width: 52 * scale, alignment: .trailing)
        }
        .padding(.horizontal, 22 * scale)
        .frame(width: OSDMetrics.levelSize.width * scale, height: OSDMetrics.levelSize.height * scale)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(content.accessibilityLabel))
    }

    private var iconStyle: AnyShapeStyle {
        switch content.style {
        case .standard: return AnyShapeStyle(Color.primary)
        case .xdr: return AnyShapeStyle(OSDPalette.goldGradient)
        case .muted: return AnyShapeStyle(Color.secondary)
        }
    }

    private var valueStyle: AnyShapeStyle {
        switch content.style {
        case .standard: return AnyShapeStyle(Color.primary)
        case .xdr: return AnyShapeStyle(OSDPalette.gold)
        case .muted: return AnyShapeStyle(Color.secondary)
        }
    }
}

/// Continuous capsule progress track (gold for the XDR range, empty when muted).
struct OSDTrack: View {
    let fraction: Double
    let style: OSDLevelContent.Style
    let scale: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let clamped = min(max(fraction, 0), 1)
            let height = geometry.size.height
            let filled = clamped <= 0 ? 0 : max(height, geometry.size.width * clamped)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor)
                Capsule(style: .continuous)
                    .fill(fillStyle)
                    .frame(width: filled)
                    .shadow(color: style == .xdr ? OSDPalette.gold.opacity(0.6) : .clear, radius: 4 * scale)
            }
        }
    }

    private var trackColor: Color {
        style == .xdr ? OSDPalette.gold.opacity(0.22) : Color.primary.opacity(0.14)
    }

    private var fillStyle: AnyShapeStyle {
        switch style {
        case .standard: return AnyShapeStyle(Color.primary.opacity(0.92))
        case .xdr: return AnyShapeStyle(OSDPalette.goldGradient)
        case .muted: return AnyShapeStyle(Color.clear)
        }
    }
}

/// Icon + multi-line text HUD.
struct OSDMessageView: View {
    let content: OSDMessageContent
    let scale: CGFloat

    var body: some View {
        HStack(alignment: .center, spacing: 12 * scale) {
            if let symbol = content.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 20 * scale, weight: .semibold))
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(Color.primary)
                    .frame(width: 26 * scale)
            }
            Text(content.text)
                .font(.system(size: 13 * scale, weight: .medium))
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(10)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20 * scale)
        .padding(.vertical, 14 * scale)
        .frame(minHeight: OSDMetrics.messageMinHeight * scale)
        .accessibilityElement(children: .combine)
    }
}

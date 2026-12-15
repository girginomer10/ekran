import SwiftUI
import EkranCore

// MARK: - Live value model

/// Local, drag-friendly copy of a live control value (brightness, contrast, volume).
///
/// - User changes update the UI immediately and are written to the service throttled (~30 writes/s);
///   the throttler always delivers the latest value, so the final position is never lost.
/// - External changes (AppState, e.g. keyboard brightness keys) are adopted only while the user is not
///   interacting, so the knob never jumps back during a drag or right after release while the service
///   is still catching up. A deferred resync picks up whatever the service settled on.
final class LiveControlModel: ObservableObject {
    @Published private(set) var value: Double = 0

    private(set) var isEditing = false
    private var hasExternalValue = false
    private var latestExternal: Double = 0
    private var lastUserChange = Date.distantPast
    private let throttler = Throttler(interval: 1.0 / 30.0)
    private var resyncWork: DispatchWorkItem?

    /// How long external updates are ignored after the last user interaction.
    private static let settleInterval: TimeInterval = 0.7
    private static let epsilon = 0.0005

    /// Called by the slider binding: applies `newValue` locally and schedules a throttled write.
    func userChanged(_ newValue: Double, write: @escaping (Double) -> Void) {
        value = newValue
        lastUserChange = Date()
        throttler.call { write(newValue) }
    }

    func setEditing(_ editing: Bool) {
        isEditing = editing
        lastUserChange = Date()
        if !editing { scheduleResync() }
    }

    /// Feeds the value currently published by the service.
    func externalChanged(_ external: Double) {
        latestExternal = external
        guard hasExternalValue else {
            hasExternalValue = true
            value = external
            return
        }
        if isEditing || Date().timeIntervalSince(lastUserChange) < Self.settleInterval {
            scheduleResync()
            return
        }
        if abs(value - external) > Self.epsilon { value = external }
    }

    private func scheduleResync() {
        resyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isEditing else { return }
            if Date().timeIntervalSince(self.lastUserChange) < Self.settleInterval {
                self.scheduleResync()
                return
            }
            if abs(self.value - self.latestExternal) > Self.epsilon { self.value = self.latestExternal }
        }
        resyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleInterval, execute: work)
    }
}

// MARK: - Slider

/// Control Center–style slider: a thick capsule track, accent fill and a round knob.
///
/// Supports an optional "boost" zone (values above `boostThreshold` are drawn amber — the XDR range),
/// discrete steps with tick marks, keyboard/VoiceOver adjustment and click-to-jump dragging.
struct MenuSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    /// Snap to multiples of `step` (relative to the lower bound). nil = continuous.
    var step: Double?
    /// Values above this are drawn with the amber boost tint. nil = no boost zone.
    var boostThreshold: Double?
    var tint: Color = .accentColor
    var trackHeight: CGFloat = 18
    var showsTicks = false
    var accessibilityLabel: String = "Value"
    var accessibilityValue: String?
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.isEnabled) private var isEnabled
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        GeometryReader { proxy in
            let metrics = SliderMetrics(width: proxy.size.width, knob: trackHeight, range: range)
            let fillWidth = metrics.fillWidth(for: value)
            ZStack(alignment: .leading) {
                track(metrics)
                fill(metrics, fillWidth: fillWidth)
                knob
                    .offset(x: fillWidth - trackHeight)
            }
            .frame(width: proxy.size.width, height: trackHeight, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(dragGesture(metrics))
        }
        .frame(height: trackHeight)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .animation(isDragging ? nil : .easeOut(duration: 0.15), value: value)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue ?? MenuFormat.percent(value))
        .accessibilityAdjustableAction { direction in
            let delta = step ?? (range.upperBound - range.lowerBound) / 20
            switch direction {
            case .increment: commit(value + delta)
            case .decrement: commit(value - delta)
            @unknown default: break
            }
        }
    }

    // MARK: Layers

    @ViewBuilder
    private func track(_ metrics: SliderMetrics) -> some View {
        ZStack(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(isHovering && isEnabled ? 0.13 : 0.10))
            if let threshold = boostThreshold, threshold < range.upperBound {
                let x = metrics.centerX(for: threshold)
                Rectangle()
                    .fill(LinearGradient(colors: [MenuPalette.xdr.opacity(0.10), MenuPalette.xdr.opacity(0.30)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(0, metrics.width - x))
                    .offset(x: x)
                Rectangle()
                    .fill(MenuPalette.xdr.opacity(0.75))
                    .frame(width: 1.5, height: trackHeight * 0.5)
                    .offset(x: x - 0.75)
            }
            if showsTicks, let step, step > 0 {
                let count = Int(((range.upperBound - range.lowerBound) / step).rounded())
                if count > 0 && count <= 40 {
                    ForEach(0...count, id: \.self) { index in
                        Circle()
                            .fill(Color.primary.opacity(0.28))
                            .frame(width: 2.5, height: 2.5)
                            .offset(x: metrics.centerX(for: range.lowerBound + Double(index) * step) - 1.25)
                    }
                }
            }
        }
        .clipShape(Capsule(style: .continuous))
    }

    @ViewBuilder
    private func fill(_ metrics: SliderMetrics, fillWidth: CGFloat) -> some View {
        let boostX = boostThreshold.map { metrics.centerX(for: $0) } ?? .greatestFiniteMagnitude
        HStack(spacing: 0) {
            Rectangle()
                .fill(tint)
                .frame(width: min(fillWidth, boostX))
            if fillWidth > boostX {
                Rectangle()
                    .fill(LinearGradient(colors: [MenuPalette.xdr, MenuPalette.xdrHot], startPoint: .leading, endPoint: .trailing))
                    .frame(width: fillWidth - boostX)
            }
        }
        .frame(width: fillWidth, height: trackHeight, alignment: .leading)
        .clipShape(Capsule(style: .continuous))
    }

    private var knob: some View {
        Circle()
            .fill(Color.white)
            .overlay {
                Circle().strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(isDragging ? 0.35 : 0.22), radius: isDragging ? 2.5 : 1.2, y: 0.5)
            .frame(width: trackHeight - 2, height: trackHeight - 2)
            .padding(1)
            .scaleEffect(isDragging ? 1.06 : 1)
    }

    // MARK: Interaction

    private func dragGesture(_ metrics: SliderMetrics) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { gesture in
                guard isEnabled else { return }
                if !isDragging {
                    isDragging = true
                    onEditingChanged(true)
                }
                commit(metrics.value(atX: gesture.location.x))
            }
            .onEnded { _ in
                guard isDragging else { return }
                isDragging = false
                onEditingChanged(false)
            }
    }

    private func commit(_ raw: Double) {
        var newValue = raw
        if let step, step > 0 {
            newValue = range.lowerBound + ((newValue - range.lowerBound) / step).rounded() * step
        }
        newValue = newValue.clamped(to: range)
        if abs(newValue - value) > 1e-6 { value = newValue }
    }
}

/// Maps between values and x positions. The knob travels from `knob/2` to `width - knob/2`.
private struct SliderMetrics {
    let width: CGFloat
    let knob: CGFloat
    let range: ClosedRange<Double>

    private var usable: CGFloat { max(1, width - knob) }
    private var span: Double { range.upperBound - range.lowerBound }

    func fraction(for value: Double) -> CGFloat {
        guard span > 0 else { return 0 }
        return CGFloat(((value - range.lowerBound) / span).clamped(to: 0...1))
    }

    /// Width of the filled part (always at least the knob).
    func fillWidth(for value: Double) -> CGFloat { knob + usable * fraction(for: value) }

    /// Center of the knob for `value`.
    func centerX(for value: Double) -> CGFloat { knob / 2 + usable * fraction(for: value) }

    func value(atX x: CGFloat) -> Double {
        let fraction = Double(((x - knob / 2) / usable).clamped(to: 0...1))
        return range.lowerBound + fraction * span
    }
}

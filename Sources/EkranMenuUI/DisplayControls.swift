import SwiftUI
import EkranCore

// MARK: - Brightness

/// Unified brightness slider. 0...1 is combined hardware + software brightness; when the display has EDR
/// headroom, XDR is allowed for it and BrightnessSettings.xdrInUnifiedRange is on, the slider continues to
/// 2 (XDR boost), drawn amber above 100%.
struct BrightnessRow: View {
    let info: DisplayInfo

    /// Live values (brightness, XDR boost).
    @ObservedObject private var state = AppState.shared
    /// Settings that shape the slider (XDR range, per-display XDR permission).
    @ObservedObject private var observer = MenuObserver.shared
    private var store: SettingsStore { .shared }
    @StateObject private var model = LiveControlModel()

    var body: some View {
        let control = state.control(info.id)
        let unified = control.supportsXDR
            && store.settings.brightness.xdrInUnifiedRange
            && store.displaySettings(for: info.key).xdrAllowed
        let upper = unified ? 2.0 : 1.0
        let external = unified ? control.unifiedLevel.clamped(to: 0...2) : control.brightness.clamped(to: 0...1)
        let shown = model.value.clamped(to: 0...upper)
        let boosting = unified && shown > 1.0005
        let id = info.id

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                RowIcon(symbol: shown < 0.35 ? "sun.min.fill" : "sun.max.fill", tint: boosting ? MenuPalette.xdrText : nil)
                MenuSlider(
                    value: Binding(get: { shown }, set: { newValue in
                        model.userChanged(newValue) { MenuActions.writeBrightness($0, for: id, unified: unified) }
                    }),
                    range: 0...upper,
                    boostThreshold: unified ? 1 : nil,
                    accessibilityLabel: "Brightness of \(state.displayName(info))",
                    accessibilityValue: boosting ? "\(MenuFormat.percent(shown)), XDR" : MenuFormat.percent(shown),
                    onEditingChanged: { model.setEditing($0) }
                )
                ValueLabel(text: MenuFormat.percent(shown), tint: boosting ? MenuPalette.xdrText : nil)
            }
            caption(control: control, unified: unified, shown: shown, boosting: boosting)
                .padding(.leading, MenuMetrics.iconColumn + 8)
        }
        .onChange(of: external, initial: true) { _, newValue in
            model.externalChanged(newValue)
        }
    }

    @ViewBuilder
    private func caption(control: DisplayControlState, unified: Bool, shown: Double, boosting: Bool) -> some View {
        HStack(spacing: 6) {
            if let error = control.lastError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(error)
            } else {
                Text(methodLabel(control))
                    .foregroundStyle(.tertiary)
                    .help(methodHelp(control))
            }
            Spacer(minLength: 4)
            if unified {
                let factor = 1 + (max(0, shown - 1)) * (control.maxXDRBoost - 1)
                Text(boosting ? String(format: "XDR %.1f×", factor) : "XDR")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(boosting ? MenuPalette.xdrText : Color.secondary.opacity(0.7))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background {
                        Capsule(style: .continuous).fill(MenuPalette.xdr.opacity(boosting ? 0.22 : 0.10))
                    }
                    .help("Drag past 100% for XDR brightness (up to \(String(format: "%.1f", control.maxXDRBoost))× on this display).")
            }
        }
        .font(.caption2)
        .padding(.trailing, MenuMetrics.valueColumn + 8)
    }

    /// The brightness method; "Detecting…" while the backend is still being discovered (DisplayControlState.isPending).
    private func methodLabel(_ control: DisplayControlState) -> String {
        control.backend == .none && control.isPending ? "Detecting…" : control.backend.label
    }

    private func methodHelp(_ control: DisplayControlState) -> String {
        switch control.backend {
        case .native: return "Brightness is controlled by macOS (built-in or Apple display)."
        case .ddc: return "Brightness is set on the monitor's backlight over DDC/CI."
        case .software: return "Brightness is simulated by dimming the image (gamma or overlay)."
        case .none:
            return control.isPending
                ? "Ekran is still finding out how brightness can be controlled on this display. A level set now is applied as soon as it knows."
                : "Brightness cannot be controlled on this display."
        }
    }
}

// MARK: - All displays

/// "All Displays" brightness slider (GeneralSettings.menuShowsCombinedSlider): sets the combined brightness
/// (hardware + software, never the XDR range) of every display whose brightness can be controlled to one value.
/// The knob shows the average of their current brightness; writes are throttled like the per-display sliders.
struct CombinedBrightnessCard: View {
    /// Live brightness values.
    @ObservedObject private var state = AppState.shared
    @StateObject private var model = LiveControlModel()

    /// The displays the slider drives: every display listed in the UI (HiDPI helpers excluded — brightness is
    /// addressed to the physical panel) whose brightness can be controlled, including displays whose backend is
    /// still being discovered (DisplayControlState.canControlBrightness).
    static func targets(in state: AppState) -> [DisplayID] {
        state.visibleDisplays.map(\.id).filter { state.control($0).canControlBrightness }
    }

    /// The card is offered only when it can move more than one display.
    static func isAvailable(in state: AppState) -> Bool {
        targets(in: state).count >= 2
    }

    var body: some View {
        let ids = Self.targets(in: state)
        let external = Self.averageBrightness(of: ids, in: state)

        MenuCard(spacing: 8) {
            HStack(spacing: 6) {
                Text("All Displays")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text(ids.count == 1 ? "1 display" : "\(ids.count) displays")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                RowIcon(symbol: model.value < 0.35 ? "sun.min.fill" : "sun.max.fill")
                MenuSlider(
                    value: Binding(get: { model.value }, set: { newValue in
                        model.userChanged(newValue) { MenuActions.writeBrightness($0, for: ids) }
                    }),
                    accessibilityLabel: "Brightness of all displays",
                    onEditingChanged: { model.setEditing($0) }
                )
                ValueLabel(text: MenuFormat.percent(model.value))
            }
            .help("Sets every display to the same brightness")
        }
        .onChange(of: external, initial: true) { _, newValue in
            model.externalChanged(newValue)
        }
    }

    private static func averageBrightness(of ids: [DisplayID], in state: AppState) -> Double {
        guard !ids.isEmpty else { return 0 }
        let total = ids.reduce(0.0) { $0 + state.control($1).brightness.clamped(to: 0...1) }
        return total / Double(ids.count)
    }
}

// MARK: - More controls (contrast, volume, input)

/// Collapsible group with the DDC extras, keeping display cards short by default.
struct MoreControlsDisclosure: View {
    let info: DisplayInfo
    let capabilities: ControlCapabilities
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: MenuMetrics.iconColumn)
                    Text(isExpanded ? "Less" : "More")
                        .foregroundStyle(.secondary)
                    if !isExpanded {
                        Text(summary)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 6, horizontalInset: 4, verticalInset: 3)
            .accessibilityLabel(isExpanded ? "Hide extra controls" : "Show \(summary)")

            if isExpanded {
                VStack(alignment: .leading, spacing: 9) {
                    if capabilities.hasContrast { ContrastRow(info: info) }
                    if capabilities.hasVolume { VolumeRow(info: info) }
                    if capabilities.hasInputSource { InputSourceRow(info: info) }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var summary: String {
        var parts: [String] = []
        if capabilities.hasContrast { parts.append("Contrast") }
        if capabilities.hasVolume { parts.append("Volume") }
        if capabilities.hasInputSource { parts.append("Input") }
        return parts.joined(separator: " · ")
    }
}

/// DDC contrast slider.
struct ContrastRow: View {
    let info: DisplayInfo
    @ObservedObject private var state = AppState.shared
    @StateObject private var model = LiveControlModel()

    var body: some View {
        let external = (state.control(info.id).contrast ?? 0.5).clamped(to: 0...1)
        let id = info.id
        HStack(spacing: 8) {
            RowIcon(symbol: "circle.lefthalf.filled")
            MenuSlider(
                value: Binding(get: { model.value }, set: { newValue in
                    model.userChanged(newValue) { MenuActions.writeContrast($0, for: id) }
                }),
                accessibilityLabel: "Contrast of \(state.displayName(info))",
                onEditingChanged: { model.setEditing($0) }
            )
            ValueLabel(text: MenuFormat.percent(model.value))
        }
        .help("Contrast")
        .onChange(of: external, initial: true) { _, newValue in model.externalChanged(newValue) }
    }
}

/// DDC volume slider with a mute button.
struct VolumeRow: View {
    let info: DisplayInfo
    @ObservedObject private var state = AppState.shared
    @StateObject private var model = LiveControlModel()

    var body: some View {
        let control = state.control(info.id)
        let external = (control.volume ?? 0).clamped(to: 0...1)
        let muted = control.isMuted ?? false
        let id = info.id
        HStack(spacing: 8) {
            Button {
                MenuActions.setMuted(!muted, for: info)
            } label: {
                RowIcon(symbol: speakerSymbol(muted: muted, level: model.value), tint: muted ? .red : nil)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(control.isMuted == nil)
            .help(muted ? "Unmute" : "Mute")
            .accessibilityLabel(muted ? "Unmute" : "Mute")

            MenuSlider(
                value: Binding(get: { model.value }, set: { newValue in
                    model.userChanged(newValue) { MenuActions.writeVolume($0, for: id) }
                }),
                tint: muted ? Color.secondary : .accentColor,
                accessibilityLabel: "Volume of \(state.displayName(info))",
                onEditingChanged: { model.setEditing($0) }
            )
            ValueLabel(text: muted ? "Muted" : MenuFormat.percent(model.value), tint: muted ? .red : nil)
        }
        .onChange(of: external, initial: true) { _, newValue in model.externalChanged(newValue) }
    }

    private func speakerSymbol(muted: Bool, level: Double) -> String {
        if muted { return "speaker.slash.fill" }
        switch level {
        case ..<0.01: return "speaker.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }
}

/// DDC input source picker (VCP 0x60).
struct InputSourceRow: View {
    let info: DisplayInfo
    /// Live input source.
    @ObservedObject private var state = AppState.shared
    /// Custom input names / extra inputs from settings.
    @ObservedObject private var observer = MenuObserver.shared
    private var store: SettingsStore { .shared }

    /// Inputs offered by default: the ones found on current monitors.
    private static let commonInputs: [UInt16] = [
        DDCInputSource.displayPort1, .displayPort2, .hdmi1, .hdmi2, .usbC,
    ].map(\.rawValue)

    var body: some View {
        let current = state.control(info.id).inputSource
        let settings = store.displaySettings(for: info.key)
        let inputs = availableInputs(current: current, custom: settings.customInputSources)
        HStack(spacing: 8) {
            RowIcon(symbol: MenuSymbol.inputSource)
            Text("Input")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Menu {
                ForEach(inputs, id: \.self) { raw in
                    let title = Self.name(for: raw, names: settings.inputSourceNames)
                    Toggle(isOn: Binding(get: { current == raw }, set: { _ in
                        guard current != raw else { return }
                        MenuActions.setInputSource(raw, name: title, for: info)
                    })) {
                        Text(title)
                    }
                }
            } label: {
                Text(current.map { Self.name(for: $0, names: settings.inputSourceNames) } ?? "Unknown")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .help("Switch the monitor's input. The display shows the selected source instead of this Mac.")
        }
    }

    private func availableInputs(current: UInt16?, custom: [UInt16]) -> [UInt16] {
        var list = Self.commonInputs
        for raw in custom + [current].compactMap({ $0 }) where !list.contains(raw) {
            list.append(raw)
        }
        return list
    }

    /// User alias (keys may be decimal or hex) or the MCCS name.
    static func name(for raw: UInt16, names: [String: String]) -> String {
        let keys = [String(raw), String(format: "0x%02X", raw), String(format: "0x%02x", raw), String(format: "%02X", raw)]
        for key in keys {
            if let alias = names[key]?.trimmingCharacters(in: .whitespaces), !alias.isEmpty { return alias }
        }
        return DDCInputSource.name(for: raw)
    }
}

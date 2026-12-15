import SwiftUI
import CoreGraphics
import EkranCore

/// Brightness: combined brightness, software dimming, transitions, brightness sync, XDR upscaling, polling.
struct BrightnessPane: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared

    private var settings: BrightnessSettings { store.settings.brightness }

    var body: some View {
        Form {
            combinedSection
            dimmingSection
            transitionSection
            syncSection
            xdrSection
            hardwareSection
        }
        .formStyle(.grouped)
    }

    // MARK: Combined brightness

    private var combinedSection: some View {
        Section {
            Toggle("Combined hardware and software brightness", isOn: $store.settings.brightness.combinedBrightness)
            SliderRow(title: "Software range", value: settings.combinedSoftwareShare, range: 0.05...0.5, step: 0.01,
                      format: Format.percent,
                      onCommit: { value in store.update { $0.brightness.combinedSoftwareShare = value } })
                .disabled(!settings.combinedBrightness)
            SliderRow(title: "Darkest software level", value: settings.minimumSoftwareBrightness, range: 0.02...0.5, step: 0.01,
                      format: Format.percent,
                      onCommit: { value in store.update { $0.brightness.minimumSoftwareBrightness = value } })
        } header: {
            Text("Combined Brightness")
        } footer: {
            SectionFooter("When the backlight reaches its minimum, Ekran keeps dimming in software so one slider covers everything from very dark to full brightness. “Software range” is the share of the slider's low end used for software dimming. “Darkest software level” prevents the picture from going completely black.")
        }
    }

    // MARK: Software dimming

    private var dimmingSection: some View {
        Section {
            Picker("Dimming method", selection: $store.settings.brightness.softwareDimmingMethod) {
                ForEach(SoftwareDimmingMethod.allCases) { method in
                    Text(method.label).tag(method)
                }
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
        } header: {
            Text("Software Dimming")
        } footer: {
            SectionFooter("Gamma table dimming changes the panel output directly and keeps the mouse pointer and screenshots unaffected. Displays without gamma support (some virtual, AirPlay and Sidecar displays) automatically use the overlay — a translucent black layer above all windows.")
        }
    }

    // MARK: Transitions

    private var transitionSection: some View {
        Section {
            Toggle("Smooth brightness transitions", isOn: $store.settings.brightness.smoothTransitions)
            SliderRow(title: "Duration", value: settings.transitionDuration, range: 0.05...1.0, step: 0.05,
                      format: Format.seconds,
                      onCommit: { value in store.update { $0.brightness.transitionDuration = value } })
                .disabled(!settings.smoothTransitions)
        } header: {
            Text("Transitions")
        } footer: {
            SectionFooter("Animates brightness changes from keys, presets and rules instead of jumping. Dragging a slider is always applied immediately.")
        }
    }

    // MARK: Sync

    private var syncSection: some View {
        Section {
            Toggle("Sync brightness between displays", isOn: $store.settings.brightness.syncFromBuiltIn)
            if settings.syncFromBuiltIn {
                Picker("Follow", selection: syncSourceBinding) {
                    Text("Built-in display").tag(DisplayKey?.none)
                    ForEach(sourceCandidates) { candidate in
                        Text(candidate.menuLabel).tag(Optional(candidate.key))
                    }
                }
                Toggle("All other displays", isOn: allTargetsBinding)
                    .disabled(syncCandidates.isEmpty)
                if !selectedTargets.isEmpty {
                    ForEach(syncCandidates) { candidate in
                        Toggle(candidate.menuLabel, isOn: targetBinding(candidate.key))
                            .disabled(selectedTargets == [candidate.key])
                            .padding(.leading, 18)
                    }
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            SectionFooter(syncFooter)
        }
    }

    private var syncFooter: String {
        var text: String
        if let source = settings.syncSource {
            let name = KnownDisplays.name(for: source, state: state, settings: store.settings)
            text = "The other displays follow brightness changes of \(name)."
            if state.display(key: source) == nil {
                text += " \(name) is not connected right now; syncing starts as soon as it is."
            }
        } else {
            text = "The other displays follow brightness changes of the built-in display — including ambient light adjustments and the brightness keys handled by macOS."
            if !state.displays.contains(where: \.isBuiltIn) {
                text += " No built-in display is active right now; syncing starts as soon as one is."
            }
        }
        if settings.syncFromBuiltIn && !selectedTargets.isEmpty {
            text += " At least one display must stay selected."
        }
        return text
    }

    /// True when `info` is the display other displays follow.
    private func isSyncSource(_ info: DisplayInfo) -> Bool {
        if let source = settings.syncSource { return info.key == source }
        return info.isBuiltIn
    }

    /// Displays that can be the sync source besides the built-in display (which is the "nil" choice).
    private var sourceCandidates: [KnownDisplay] {
        var result = state.visibleDisplays
            .filter { !$0.isBuiltIn }
            .map { KnownDisplay(key: $0.key, name: state.displayName($0), displayID: $0.id) }
        if let source = settings.syncSource, !result.contains(where: { $0.key == source }),
           state.display(key: source)?.isBuiltIn != true {
            result.append(KnownDisplay(key: source, name: KnownDisplays.name(for: source, state: state, settings: store.settings), displayID: nil))
        }
        return result
    }

    /// Displays that can follow the source (every display except the source itself).
    private var syncCandidates: [KnownDisplay] {
        var result = state.visibleDisplays
            .filter { !isSyncSource($0) }
            .map { KnownDisplay(key: $0.key, name: state.displayName($0), displayID: $0.id) }
        for key in selectedTargets where !result.contains(where: { $0.key == key }) {
            result.append(KnownDisplay(key: key, name: KnownDisplays.name(for: key, state: state, settings: store.settings), displayID: nil))
        }
        return result
    }

    /// Keys of the built-in displays that can be identified right now: online ones first, then soft-disconnected panels
    /// (they stay online for the window server, so CoreGraphics still reports them as built-in). A panel whose lid is
    /// closed is not online at all and cannot be told apart from other offline displays.
    private var identifiableBuiltInKeys: [DisplayKey] {
        let online = state.displays.filter(\.isBuiltIn).map(\.key)
        let disconnected = state.disconnectedDisplays.filter { CGDisplayIsBuiltin($0.id) == 1 }.map(\.key)
        return online + disconnected.filter { !online.contains($0) }
    }

    /// The key of the display the others follow, as the brightness service picks it: `syncSource`, else the built-in
    /// display (identifiableBuiltInKeys.first). nil while the built-in display cannot be identified.
    private var sourceKey: DisplayKey? {
        if let source = settings.syncSource { return source }
        if let online = state.displays.first(where: \.isBuiltIn) { return online.key }
        return state.disconnectedDisplays.first { CGDisplayIsBuiltin($0.id) == 1 }?.key
    }

    /// Explicitly chosen targets in settings order, never the source; empty = all other displays. This is
    /// BrightnessSettings.explicitSyncTargets(excluding:), the one reading of syncTargets the service uses too, so a
    /// list that only holds the source shows (and works) as "All other displays".
    private var selectedTargets: [DisplayKey] {
        guard let explicit = settings.explicitSyncTargets(excluding: sourceKey) else { return [] }
        var seen = Set<DisplayKey>()
        return settings.syncTargets.filter { explicit.contains($0) && seen.insert($0).inserted }
    }

    private var syncSourceBinding: Binding<DisplayKey?> {
        Binding(
            get: { settings.syncSource },
            set: { source in
                guard source != settings.syncSource else { return }
                // Filter the effective selection (not raw syncTargets) so a dormant previous-source key left over
                // from clamshell mode cannot resurface and turn "All other displays" off when switching Follow.
                let currentTargets = selectedTargets
                // The new source's key, also while it is offline: an external display by its key, the built-in
                // display wherever it can be identified.
                let sourceKeys = source.map { Set([$0]) } ?? Set(identifiableBuiltInKeys)
                store.update { settings in
                    settings.brightness.syncSource = source
                    // A display cannot follow itself. When nothing but the source would remain the list ends up
                    // empty, which means "all other displays".
                    settings.brightness.syncTargets = currentTargets.filter { !sourceKeys.contains($0) }
                }
                SettingsLog.info("Brightness sync source: \(source.map { KnownDisplays.name(for: $0, state: state, settings: store.settings) } ?? "built-in display")")
            }
        )
    }

    private var allTargetsBinding: Binding<Bool> {
        Binding(
            get: { selectedTargets.isEmpty },
            set: { all in
                let keys = all ? [] : syncCandidates.map(\.key)
                store.update { $0.brightness.syncTargets = keys }
            }
        )
    }

    private func targetBinding(_ key: DisplayKey) -> Binding<Bool> {
        Binding(
            get: { selectedTargets.contains(key) },
            set: { enabled in
                let current = selectedTargets
                store.update { settings in
                    if enabled {
                        settings.brightness.syncTargets = current.contains(key) ? current : current + [key]
                    } else if current.count > 1 {
                        settings.brightness.syncTargets = current.filter { $0 != key }
                    }
                }
            }
        )
    }

    // MARK: XDR

    private var xdrSection: some View {
        Section {
            Toggle("Continue sliders and brightness keys into the XDR range", isOn: $store.settings.brightness.xdrInUnifiedRange)
            Picker("Upscaling method", selection: $store.settings.brightness.xdrMethod) {
                ForEach(XDRUpscalingMethod.allCases) { method in
                    Text(method.label).tag(method)
                }
            }
            SliderRow(title: "Maximum boost", value: settings.xdrMaxBoost, range: 1.1...4.0, step: 0.1,
                      format: Format.multiplier,
                      onCommit: { value in store.update { $0.brightness.xdrMaxBoost = value } })
            if xdrDisplays.isEmpty {
                LabeledContent("Capable displays") {
                    Text("None connected").foregroundStyle(.secondary)
                }
            } else {
                ForEach(xdrDisplays) { display in
                    LabeledContent(state.displayName(display)) {
                        Text(xdrDescription(display)).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("XDR / HDR Brightness Upscaling")
        } footer: {
            SectionFooter("Uses the extra headroom (EDR) of XDR and HDR displays to go beyond the standard maximum brightness. The EDR overlay works with all content; EDR + gamma uses less GPU but can shift colors in some apps. The boost is also limited by each display's headroom. Higher brightness increases power use and heat.")
        }
    }

    private var xdrDisplays: [DisplayInfo] {
        state.visibleDisplays.filter { state.control($0.id).supportsXDR || $0.edrHeadroom > 1.01 }
    }

    private func xdrDescription(_ display: DisplayInfo) -> String {
        let control = state.control(display.id)
        if control.supportsXDR {
            return String(format: "Up to %.1f×", control.maxXDRBoost)
        }
        return String(format: "Headroom %.1f×", display.edrHeadroom)
    }

    // MARK: Hardware & startup

    private var hardwareSection: some View {
        Section {
            Picker("Re-read DDC values", selection: $store.settings.brightness.ddcPollInterval) {
                ForEach(pollOptions, id: \.self) { interval in
                    Text(pollLabel(interval)).tag(interval)
                }
            }
            Toggle("Restore brightness at launch and when displays connect", isOn: $store.settings.brightness.restoreOnLaunch)
        } header: {
            Text("Hardware & Startup")
        } footer: {
            SectionFooter("Polling picks up changes made with the monitor's own buttons. Leave it off if your monitor flickers or wakes up when it is read. Restoring re-applies the last brightness Ekran set for each display.")
        }
    }

    private var pollOptions: [Double] {
        var options: [Double] = [0, 5, 10, 30, 60, 300]
        if !options.contains(settings.ddcPollInterval) {
            options.append(settings.ddcPollInterval)
            options.sort()
        }
        return options
    }

    private func pollLabel(_ interval: Double) -> String {
        if interval <= 0 { return "Never" }
        if interval < 60 { return "Every \(Int(interval)) seconds" }
        if interval == 60 { return "Every minute" }
        return "Every \(Int(interval / 60)) minutes"
    }
}

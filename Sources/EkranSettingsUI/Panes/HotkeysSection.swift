import SwiftUI
import EkranCore

/// Keyboard › Shortcuts: global hotkey bindings with recorder, parameters, enable switch and delete.
struct HotkeysSection: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var confirmRestore = false

    var body: some View {
        Section {
            if store.settings.hotkeys.isEmpty {
                Text("No shortcuts. Use “Add Shortcut” to create one.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.settings.hotkeys) { binding in
                    HotkeyRow(binding: binding, conflict: conflictingIDs.contains(binding.id), knownDisplays: knownDisplays(for: binding))
                }
            }
        } header: {
            HStack {
                Text("Shortcuts")
                Spacer()
                addMenu
            }
        } footer: {
            SectionFooter("Global shortcuts work in every app. Click a shortcut field and press the new combination — Esc cancels, Delete clears. Shortcuts need ⌘, ⌥ or ⌃ unless they use a function key. Display actions target the display under the mouse unless you pick one. Input source, power mode and resolution shortcuts switch to the value you pick; input sources include the custom inputs and names from Displays › DDC.")
        }
        .confirmationDialog("Restore the default shortcuts?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore Defaults", role: .destructive) {
                store.update { $0.hotkeys = HotkeyBinding.defaults.map { HotkeyBinding(action: $0.action, combo: $0.combo, enabled: $0.enabled) } }
                SettingsLog.info("Restored default shortcuts")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All current shortcuts are replaced by Ekran's defaults.")
        }
    }

    private var addMenu: some View {
        Menu {
            Section("Actions") {
                ForEach(HotkeyAction.simpleActions, id: \.self) { action in
                    Button(action.label) { add(action) }
                }
            }
            Section("Display Settings") {
                ForEach(parameterizedActions, id: \.self) { action in
                    Button(action.label) { add(action) }
                }
            }
            let screens = store.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }
            if !screens.isEmpty {
                Section("Virtual Screens") {
                    ForEach(screens) { screen in
                        Button("Toggle “\(screen.name)”") { add(.toggleVirtualScreen(screen.id)) }
                    }
                }
            }
            if !store.settings.presets.isEmpty {
                Section("Presets") {
                    ForEach(store.settings.presets) { preset in
                        Button("Apply “\(preset.name)”") { add(.applyPreset(preset.id)) }
                    }
                }
            }
            Divider()
            Button("Restore Default Shortcuts…") { confirmRestore = true }
        } label: {
            Label("Add Shortcut", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    /// Actions with a value to pick (edited in the row after adding), with sensible starting values.
    private var parameterizedActions: [HotkeyAction] {
        [.setInputSource(nil, DDCInputSource.hdmi1.rawValue), .setPowerMode(nil, .standby), defaultResolutionAction]
    }

    /// "Set resolution" starts with the main display and its current mode.
    private var defaultResolutionAction: HotkeyAction {
        let fallback = DisplayModeSpec(width: 1920, height: 1080, hiDPI: false)
        guard let main = state.mainVisibleDisplay else { return .setResolution(nil, fallback) }
        let spec = state.effectiveMode(of: main)?.spec ?? ModeSpecs.specs(forDisplay: main.id, state: state).first ?? fallback
        return .setResolution(main.key, spec)
    }

    /// Bindings whose (enabled) combination is used by another enabled binding.
    private var conflictingIDs: Set<UUID> {
        var byCombo: [KeyCombo: [UUID]] = [:]
        for binding in store.settings.hotkeys where binding.enabled {
            if let combo = binding.combo { byCombo[combo, default: []].append(binding.id) }
        }
        return Set(byCombo.values.filter { $0.count > 1 }.flatMap { $0 })
    }

    private func knownDisplays(for binding: HotkeyBinding) -> [KnownDisplay] {
        guard let parameter = binding.action.displayParameter else { return [] }
        return KnownDisplays.list(state: state, settings: store.settings, including: parameter.map { [$0] } ?? [])
    }

    private func add(_ action: HotkeyAction) {
        store.update { $0.hotkeys.append(HotkeyBinding(action: action, combo: nil, enabled: true)) }
        SettingsLog.info("Added shortcut for \(action.label)")
    }
}

/// One shortcut row.
private struct HotkeyRow: View {
    let binding: HotkeyBinding
    let conflict: Bool
    let knownDisplays: [KnownDisplay]

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    /// Mode specs offered for "Set resolution" (empty for other actions and for displays that are not connected).
    @State private var modeSpecs: [DisplayModeSpec] = []

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: binding.action.symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(binding.action.label)
                parameterView
            }
            Spacer(minLength: 8)
            if conflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("This shortcut is also assigned to another action")
            }
            ShortcutRecorder(combo: comboBinding)
                .frame(width: 150, height: 24)
            Toggle("Enabled", isOn: enabledBinding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(binding.enabled ? "Disable this shortcut" : "Enable this shortcut")
            Button {
                store.update { $0.hotkeys.removeAll { $0.id == binding.id } }
                SettingsLog.info("Removed shortcut for \(binding.action.label)")
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete this shortcut")
        }
        .opacity(binding.enabled ? 1 : 0.6)
        .task(id: modeListKey) {
            loadModes()
        }
    }

    // MARK: Parameters

    @ViewBuilder private var parameterView: some View {
        switch binding.action {
        case .toggleVirtualScreen(let id):
            Text(store.settings.virtualScreens.first(where: { $0.id == id })?.name ?? "Missing virtual screen")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .applyPreset(let id):
            Text(store.settings.presets.first(where: { $0.id == id })?.name ?? "Missing preset")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .setInputSource(let key, let value):
            HStack(spacing: 6) {
                displayPicker
                Picker("Input source", selection: inputBinding) {
                    ForEach(inputOptions(for: key, current: value), id: \.self) { raw in
                        Text(inputLabel(raw, for: key)).tag(raw)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
        case .setPowerMode:
            HStack(spacing: 6) {
                displayPicker
                Picker("Power mode", selection: powerBinding) {
                    ForEach(DDCPowerMode.allCases, id: \.self) { mode in
                        Text(mode.name).tag(mode)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
        case .setResolution(let key, let spec):
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    displayPicker
                    if !modeSpecs.isEmpty {
                        Picker("Resolution", selection: specBinding) {
                            if !modeSpecs.contains(spec) {
                                Text(spec.label).tag(spec)
                            }
                            ForEach(modeSpecs, id: \.self) { candidate in
                                Text(candidate.label).tag(candidate)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                if modeSpecs.isEmpty {
                    // The display is not connected (or reports no modes): enter the resolution by hand.
                    ManualModeFields(mode: manualSpecBinding)
                        .controlSize(.small)
                    Text(spec.width > 0 && spec.height > 0
                         ? (key == nil ? "No display reports its modes right now." : "This display is not connected — enter the resolution manually.")
                         : "Enter a width and a height.")
                        .font(.caption)
                        .foregroundStyle(spec.width > 0 && spec.height > 0 ? Color.secondary : Color.red)
                }
            }
        default:
            if binding.action.isDisplayScoped {
                displayPicker
            }
        }
    }

    private var displayPicker: some View {
        Picker("Display", selection: displayBinding) {
            Text("Display under the mouse").tag(DisplayKey?.none)
            ForEach(knownDisplays) { display in
                Text(display.menuLabel).tag(Optional(display.key))
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }

    // MARK: Input sources

    /// Standard MCCS inputs plus the custom inputs defined for the display (for "under the mouse": for any display).
    private func inputOptions(for key: DisplayKey?, current: UInt16) -> [UInt16] {
        var list = DDCInputSource.allCases.map(\.rawValue)
        for settings in inputSettings(for: key) {
            for raw in settings.customInputSources where !list.contains(raw) { list.append(raw) }
        }
        if !list.contains(current) { list.append(current) }
        return list
    }

    private func inputLabel(_ raw: UInt16, for key: DisplayKey?) -> String {
        let custom = inputSettings(for: key).lazy.compactMap { $0.inputSourceName(for: raw) }.first
        return "\(custom ?? DDCInputSource.name(for: raw)) (\(Format.hex(raw)))"
    }

    private func inputSettings(for key: DisplayKey?) -> [DisplaySettings] {
        if let key { return [store.displaySettings(for: key)] }
        return store.settings.displays.sorted { $0.key < $1.key }.map(\.value)
    }

    // MARK: Resolutions

    private struct ModeListKey: Hashable {
        let display: DisplayKey?
        let connected: [DisplayID]
    }

    /// Reloads the mode list when the chosen display or the set of connected displays changes.
    private var modeListKey: ModeListKey? {
        guard case .setResolution(let key, _) = binding.action else { return nil }
        return ModeListKey(display: key, connected: state.visibleDisplays.map(\.id))
    }

    private func loadModes() {
        guard case .setResolution(let key, _) = binding.action else {
            modeSpecs = []
            return
        }
        if let key {
            modeSpecs = state.display(key: key).map { ModeSpecs.specs(forDisplay: $0.id, state: state) } ?? []
        } else {
            modeSpecs = ModeSpecs.specs(forDisplays: state.visibleDisplays.map(\.id), state: state)
        }
    }

    /// When "Set resolution" moves to another connected display, keeps the resolution if that display offers it
    /// (at the same or, failing that, its best refresh rate) and otherwise starts from that display's current mode.
    private func retargeted(_ action: HotkeyAction, to key: DisplayKey?) -> HotkeyAction {
        guard case .setResolution(_, let spec) = action, let key, let info = state.display(key: key) else {
            return action.with(display: key)
        }
        let specs = ModeSpecs.specs(forDisplay: info.id, state: state)
        if specs.isEmpty || specs.contains(spec) { return .setResolution(key, spec) }
        if let sameSize = specs.first(where: { $0.width == spec.width && $0.height == spec.height && $0.hiDPI == spec.hiDPI }) {
            return .setResolution(key, sameSize)
        }
        return .setResolution(key, state.effectiveMode(of: info)?.spec ?? specs[0])
    }

    // MARK: Bindings

    private func update(_ mutate: (inout HotkeyBinding) -> Void) {
        store.update { settings in
            guard let index = settings.hotkeys.firstIndex(where: { $0.id == binding.id }) else { return }
            mutate(&settings.hotkeys[index])
        }
    }

    private var comboBinding: Binding<KeyCombo?> {
        Binding(
            get: { store.settings.hotkeys.first(where: { $0.id == binding.id })?.combo },
            set: { combo in update { $0.combo = combo } }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { binding.enabled },
            set: { enabled in update { $0.enabled = enabled } }
        )
    }

    private var displayBinding: Binding<DisplayKey?> {
        Binding(
            get: { binding.action.displayParameter ?? nil },
            set: { key in
                let action = retargeted(binding.action, to: key)
                update { $0.action = action }
            }
        )
    }

    private var inputBinding: Binding<UInt16> {
        Binding(
            get: {
                if case .setInputSource(_, let value) = binding.action { return value }
                return 0
            },
            set: { value in
                update { hotkey in
                    if case .setInputSource(let key, _) = hotkey.action { hotkey.action = .setInputSource(key, value) }
                }
            }
        )
    }

    private var powerBinding: Binding<DDCPowerMode> {
        Binding(
            get: {
                if case .setPowerMode(_, let mode) = binding.action { return mode }
                return .on
            },
            set: { mode in
                update { hotkey in
                    if case .setPowerMode(let key, _) = hotkey.action { hotkey.action = .setPowerMode(key, mode) }
                }
            }
        )
    }

    private var specBinding: Binding<DisplayModeSpec> {
        Binding(
            get: {
                if case .setResolution(_, let spec) = binding.action { return spec }
                return DisplayModeSpec(width: 0, height: 0, hiDPI: false)
            },
            set: { spec in
                update { hotkey in
                    if case .setResolution(let key, _) = hotkey.action { hotkey.action = .setResolution(key, spec) }
                }
            }
        )
    }

    private var manualSpecBinding: Binding<DisplayModeSpec?> {
        Binding(
            get: { specBinding.wrappedValue },
            set: { spec in
                if let spec { specBinding.wrappedValue = spec }
            }
        )
    }
}

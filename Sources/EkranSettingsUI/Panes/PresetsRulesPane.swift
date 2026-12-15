import SwiftUI
import EkranCore

/// Presets & Rules: configuration presets, configuration protection and automation rules.
struct PresetsRulesPane: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var newPresetName = ""
    @State private var pendingReplace: String?
    @State private var pendingPresetDelete: ConfigurationPreset?
    @State private var editingRule: RuleDraft?
    @State private var pendingRuleDelete: AutomationRule?

    var body: some View {
        Form {
            presetsSection
            protectionSection
            rulesSection
        }
        .formStyle(.grouped)
        .sheet(item: $editingRule) { draft in
            RuleEditor(draft: draft)
        }
        .alert("Replace the preset “\(pendingReplace ?? "")”?",
               isPresented: Binding(get: { pendingReplace != nil }, set: { if !$0 { pendingReplace = nil } })) {
            Button("Replace", role: .destructive) {
                if let name = pendingReplace { saveCurrentConfiguration(named: name, replacing: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A preset with this name already exists. It will be replaced by the current configuration.")
        }
        .alert(presetDeleteTitle, isPresented: Binding(get: { pendingPresetDelete != nil }, set: { if !$0 { pendingPresetDelete = nil } }),
               presenting: pendingPresetDelete) { preset in
            Button("Delete", role: .destructive) { deletePreset(preset) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Shortcuts and rules that apply this preset stop working.")
        }
        .alert(ruleDeleteTitle, isPresented: Binding(get: { pendingRuleDelete != nil }, set: { if !$0 { pendingRuleDelete = nil } }),
               presenting: pendingRuleDelete) { rule in
            Button("Delete", role: .destructive) {
                store.update { $0.rules.removeAll { $0.id == rule.id } }
                SettingsLog.info("Deleted rule \(rule.name)")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Presets

    private var presetsSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("New preset", text: $newPresetName, prompt: Text("Preset name, e.g. Desk"))
                    .labelsHidden()
                    .onSubmit(saveCurrentConfiguration)
                Button("Save Current Configuration", action: saveCurrentConfiguration)
                    .disabled(trimmedPresetName.isEmpty || Services.automation == nil)
            }
            if store.settings.presets.isEmpty {
                Text("No presets yet. Arrange your displays, then save the configuration under a name.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.settings.presets) { preset in
                    PresetRow(preset: preset,
                              onApply: { applyPreset(preset) },
                              onDelete: { pendingPresetDelete = preset })
                }
            }
        } header: {
            Text("Presets")
        } footer: {
            SectionFooter("A preset remembers resolutions, arrangement, main display, mirroring, brightness, color and connected displays. The checkboxes choose which parts are restored when it is applied — from here, the menu, a shortcut, a rule or the command line (ekran preset apply --name=…).")
        }
    }

    private var trimmedPresetName: String {
        newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveCurrentConfiguration() {
        let name = trimmedPresetName
        guard !name.isEmpty else { return }
        if store.settings.presets.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            pendingReplace = name
        } else {
            saveCurrentConfiguration(named: name, replacing: false)
        }
    }

    private func saveCurrentConfiguration(named name: String, replacing: Bool) {
        pendingReplace = nil
        guard let automation = Services.automation else { return }
        if replacing {
            for preset in store.settings.presets where preset.name.caseInsensitiveCompare(name) == .orderedSame {
                automation.deletePreset(preset.id)
            }
        }
        let preset = automation.saveCurrentConfiguration(name: name)
        newPresetName = ""
        SettingsLog.info("Saved preset \(preset.name)")
        AppState.shared.notify("Saved preset “\(preset.name)”")
    }

    private func applyPreset(_ preset: ConfigurationPreset) {
        guard let automation = Services.automation else {
            UIAction.fail("Apply preset", "Automation is not available.")
            return
        }
        automation.applyPreset(preset.id)
        SettingsLog.info("Applied preset \(preset.name)")
    }

    private func deletePreset(_ preset: ConfigurationPreset) {
        pendingPresetDelete = nil
        if let automation = Services.automation {
            automation.deletePreset(preset.id)
        } else {
            store.update { $0.presets.removeAll { $0.id == preset.id } }
        }
        SettingsLog.info("Deleted preset \(preset.name)")
    }

    private var presetDeleteTitle: String {
        guard let pendingPresetDelete else { return "Delete preset?" }
        return "Delete the preset “\(pendingPresetDelete.name)”?"
    }

    // MARK: Protection

    private var protectionSection: some View {
        Section {
            Toggle(isOn: store.binding(\.protection.enabled)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Protect display configuration")
                    Text("Restore protected settings when something else changes them")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Group {
                protectionToggle("Resolution and refresh rate", "Re-applies the mode you chose when a display comes back with another one (after sleep, reconnect or a game).", \.protectMode)
                protectionToggle("Rotation", "Keeps the rotation you set.", \.protectRotation)
                protectionToggle("Main display", "Keeps the menu bar on the display you made main.", \.protectMainDisplay)
                protectionToggle("Arrangement", "Moves displays back when macOS reshuffles them (common with docks).", \.protectArrangement)
                protectionToggle("Mirroring", "Restores mirror sets you created.", \.protectMirroring)
                protectionToggle("Color profile", "Re-assigns the color profile you picked.", \.protectColorProfile)
                protectionToggle("HDR", "Keeps HDR on or off as you set it.", \.protectHDR)
            }
            .disabled(!store.settings.protection.enabled)
        } header: {
            Text("Configuration Protection")
        } footer: {
            SectionFooter("Ekran remembers what you change through Ekran and restores it when macOS, another app or a reconnect overrides it.")
        }
    }

    private func protectionToggle(_ title: String, _ detail: String, _ keyPath: WritableKeyPath<ProtectionSettings, Bool>) -> some View {
        Toggle(isOn: store.binding((\AppSettings.protection).appending(path: keyPath))) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 14)
    }

    // MARK: Rules

    private var rulesSection: some View {
        Section {
            if store.settings.rules.isEmpty {
                Text("No rules yet. Rules run actions automatically, for example “when the TV connects, apply the Movie preset”.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.settings.rules) { rule in
                    RuleRow(rule: rule,
                            onEdit: { editingRule = RuleDraft(rule: rule) },
                            onDelete: { pendingRuleDelete = rule })
                }
            }
        } header: {
            HStack {
                Text("Automation Rules")
                Spacer()
                Button {
                    editingRule = RuleDraft.newRule()
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        } footer: {
            SectionFooter("Rules run their actions in order after the trigger, once the optional delay has passed (displays need a moment to settle after connecting or waking).")
        }
    }

    private var ruleDeleteTitle: String {
        guard let pendingRuleDelete else { return "Delete rule?" }
        return "Delete the rule “\(pendingRuleDelete.name)”?"
    }
}

/// One preset with inline rename, apply, include options and delete.
private struct PresetRow: View {
    let preset: ConfigurationPreset
    let onApply: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var store = SettingsStore.shared
    @State private var name: String
    @FocusState private var nameFocused: Bool

    init(preset: ConfigurationPreset, onApply: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.preset = preset
        self.onApply = onApply
        self.onDelete = onDelete
        _name = State(initialValue: preset.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                TextField("Preset name", text: $name)
                    .textFieldStyle(.plain)
                    .fontWeight(.medium)
                    .focused($nameFocused)
                    .onSubmit(commitName)
                    .help("Click to rename")
                Spacer()
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(displayNames)
                Button("Apply", action: onApply)
                Button(action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete this preset")
            }
            HStack(spacing: 14) {
                Toggle("Resolution", isOn: includeBinding(\.includesModes))
                Toggle("Arrangement", isOn: includeBinding(\.includesArrangement))
                Toggle("Brightness", isOn: includeBinding(\.includesBrightness))
                Toggle("Color", isOn: includeBinding(\.includesColor))
                Toggle("Connections", isOn: includeBinding(\.includesConnections))
            }
            .toggleStyle(.checkbox)
            .font(.caption)
            .padding(.leading, 28)
        }
        .padding(.vertical, 2)
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitName() }
        }
        .onChange(of: preset.name) { _, newName in
            if !nameFocused { name = newName }
        }
    }

    private var summary: String {
        let count = preset.displays.count
        let displays = count == 1 ? "1 display" : "\(count) displays"
        return "\(displays) · \(preset.createdAt.formatted(date: .abbreviated, time: .omitted))"
    }

    private var displayNames: String {
        let names = preset.displays.values.compactMap(\.name).sorted()
        return names.isEmpty ? "No display details" : names.joined(separator: ", ")
    }

    private func commitName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            name = preset.name
            return
        }
        guard trimmed != preset.name else { return }
        store.update { settings in
            guard let index = settings.presets.firstIndex(where: { $0.id == preset.id }) else { return }
            settings.presets[index].name = trimmed
        }
        name = trimmed
        SettingsLog.info("Renamed preset to \(trimmed)")
    }

    private func includeBinding(_ keyPath: WritableKeyPath<ConfigurationPreset, Bool>) -> Binding<Bool> {
        Binding(
            get: { preset[keyPath: keyPath] },
            set: { value in
                store.update { settings in
                    guard let index = settings.presets.firstIndex(where: { $0.id == preset.id }) else { return }
                    settings.presets[index][keyPath: keyPath] = value
                }
            }
        )
    }
}

/// One rule with enable switch, summary, edit and delete.
private struct RuleRow: View {
    let rule: AutomationRule
    let onEdit: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared

    var body: some View {
        HStack(spacing: 10) {
            Toggle("Enabled", isOn: Binding(
                get: { rule.enabled },
                set: { enabled in
                    store.update { settings in
                        guard let index = settings.rules.firstIndex(where: { $0.id == rule.id }) else { return }
                        settings.rules[index].enabled = enabled
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.name).fontWeight(.medium)
                Text(RuleDescriber.summary(of: rule, state: state, settings: store.settings))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Edit…", action: onEdit)
            Button(action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete this rule")
        }
        .opacity(rule.enabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onEdit)
    }
}

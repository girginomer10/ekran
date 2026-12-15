import SwiftUI
import EkranCore

// MARK: - Editing models

enum TriggerKind: String, CaseIterable, Identifiable {
    case displayConnected, displayDisconnected, appLaunched, systemWoke, displayCountIs

    var id: String { rawValue }

    var label: String {
        switch self {
        case .displayConnected: return "A display connects"
        case .displayDisconnected: return "A display disconnects"
        case .appLaunched: return "Ekran launches"
        case .systemWoke: return "The Mac wakes from sleep"
        case .displayCountIs: return "The number of displays changes to"
        }
    }
}

enum ActionKind: String, CaseIterable, Identifiable {
    case applyPreset, setMode, setBrightness, setMainDisplay, mirror, stopMirroring, enableHiDPIMirror
    case disconnectDisplay, reconnectDisplay, reconnectAllDisplays, connectVirtualScreen, disconnectVirtualScreen, startPIP

    var id: String { rawValue }

    var label: String {
        switch self {
        case .applyPreset: return "Apply preset"
        case .setMode: return "Set resolution"
        case .setBrightness: return "Set brightness"
        case .setMainDisplay: return "Set main display"
        case .mirror: return "Mirror display"
        case .stopMirroring: return "Stop mirroring"
        case .enableHiDPIMirror: return "Enable HiDPI"
        case .disconnectDisplay: return "Disconnect display"
        case .reconnectDisplay: return "Reconnect display"
        case .reconnectAllDisplays: return "Reconnect all displays"
        case .connectVirtualScreen: return "Connect virtual screen"
        case .disconnectVirtualScreen: return "Disconnect virtual screen"
        case .startPIP: return "Start Picture in Picture"
        }
    }

    var needsDisplay: Bool {
        switch self {
        case .setMode, .setMainDisplay, .mirror, .stopMirroring, .enableHiDPIMirror, .disconnectDisplay, .reconnectDisplay, .startPIP:
            return true
        default:
            return false
        }
    }
}

/// Editable form of a RuleAction.
struct ActionDraft: Identifiable, Equatable {
    let id: UUID
    var kind: ActionKind
    var presetID: UUID?
    var display: DisplayKey?
    var virtualScreenID: UUID?
    var brightness: Double
    var master: DisplayKey?
    var mode: DisplayModeSpec?

    init(kind: ActionKind) {
        id = UUID()
        self.kind = kind
        brightness = 0.6
    }

    init(action: RuleAction) {
        self.init(kind: .reconnectAllDisplays)
        switch action {
        case .applyPreset(let preset): kind = .applyPreset; presetID = preset
        case .disconnectDisplay(let key): kind = .disconnectDisplay; display = key
        case .reconnectDisplay(let key): kind = .reconnectDisplay; display = key
        case .reconnectAllDisplays: kind = .reconnectAllDisplays
        case .setMainDisplay(let key): kind = .setMainDisplay; display = key
        case .connectVirtualScreen(let screen): kind = .connectVirtualScreen; virtualScreenID = screen
        case .disconnectVirtualScreen(let screen): kind = .disconnectVirtualScreen; virtualScreenID = screen
        case .setBrightness(let key, let value): kind = .setBrightness; display = key; brightness = value
        case .startPIP(let key): kind = .startPIP; display = key
        case .mirror(let key, let of): kind = .mirror; display = key; master = of
        case .stopMirroring(let key): kind = .stopMirroring; display = key
        case .enableHiDPIMirror(let key): kind = .enableHiDPIMirror; display = key
        case .setMode(let key, let spec): kind = .setMode; display = key; mode = spec
        }
    }

    /// The RuleAction, or nil while required parameters are missing.
    var action: RuleAction? {
        switch kind {
        case .applyPreset: return presetID.map { .applyPreset($0) }
        case .disconnectDisplay: return display.map { .disconnectDisplay($0) }
        case .reconnectDisplay: return display.map { .reconnectDisplay($0) }
        case .reconnectAllDisplays: return .reconnectAllDisplays
        case .setMainDisplay: return display.map { .setMainDisplay($0) }
        case .connectVirtualScreen: return virtualScreenID.map { .connectVirtualScreen($0) }
        case .disconnectVirtualScreen: return virtualScreenID.map { .disconnectVirtualScreen($0) }
        case .setBrightness: return .setBrightness(display, brightness.clamped(to: 0...1))
        case .startPIP: return display.map { .startPIP($0) }
        case .mirror:
            guard let display, let master, display != master else { return nil }
            return .mirror(display, of: master)
        case .stopMirroring: return display.map { .stopMirroring($0) }
        case .enableHiDPIMirror: return display.map { .enableHiDPIMirror($0) }
        case .setMode:
            guard let display, let mode, mode.width > 0, mode.height > 0 else { return nil }
            return .setMode(display, mode)
        }
    }
}

/// Editable form of an AutomationRule.
struct RuleDraft: Identifiable {
    let id: UUID
    let isNew: Bool
    var name: String
    var enabled: Bool
    var trigger: TriggerKind
    var triggerDisplay: DisplayKey?
    var triggerCount: Int
    var delay: Double
    var actions: [ActionDraft]

    init(rule: AutomationRule) {
        id = rule.id
        isNew = false
        name = rule.name
        enabled = rule.enabled
        delay = rule.delay
        actions = rule.actions.map(ActionDraft.init(action:))
        triggerDisplay = nil
        triggerCount = 2
        switch rule.trigger {
        case .displayConnected(let key): trigger = .displayConnected; triggerDisplay = key
        case .displayDisconnected(let key): trigger = .displayDisconnected; triggerDisplay = key
        case .appLaunched: trigger = .appLaunched
        case .systemWoke: trigger = .systemWoke
        case .displayCountIs(let count): trigger = .displayCountIs; triggerCount = count
        }
    }

    private init() {
        id = UUID()
        isNew = true
        name = "New Rule"
        enabled = true
        trigger = .displayConnected
        triggerDisplay = nil
        triggerCount = 2
        delay = 1.5
        actions = []
    }

    static func newRule() -> RuleDraft { RuleDraft() }

    var ruleTrigger: RuleTrigger {
        switch trigger {
        case .displayConnected: return .displayConnected(triggerDisplay)
        case .displayDisconnected: return .displayDisconnected(triggerDisplay)
        case .appLaunched: return .appLaunched
        case .systemWoke: return .systemWoke
        case .displayCountIs: return .displayCountIs(triggerCount)
        }
    }

    var validationProblem: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a name." }
        if actions.isEmpty { return "Add at least one action." }
        if let index = actions.firstIndex(where: { $0.action == nil }) { return "Complete action \(index + 1)." }
        return nil
    }

    func makeRule() -> AutomationRule? {
        guard validationProblem == nil else { return nil }
        return AutomationRule(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), enabled: enabled,
                              trigger: ruleTrigger, actions: actions.compactMap(\.action), delay: delay)
    }
}

// MARK: - Descriptions

enum RuleDescriber {
    static func summary(of rule: AutomationRule, state: AppState, settings: AppSettings) -> String {
        let trigger = describe(rule.trigger, state: state, settings: settings)
        let actions = rule.actions.map { describe($0, state: state, settings: settings) }.joined(separator: ", ")
        let delay = rule.delay > 0 ? " (after \(Format.seconds(rule.delay)))" : ""
        return "When \(trigger)\(delay): \(actions.isEmpty ? "no actions" : actions)"
    }

    static func describe(_ trigger: RuleTrigger, state: AppState, settings: AppSettings) -> String {
        switch trigger {
        case .displayConnected(let key):
            return key.map { "\(name($0, state, settings)) connects" } ?? "any display connects"
        case .displayDisconnected(let key):
            return key.map { "\(name($0, state, settings)) disconnects" } ?? "any display disconnects"
        case .appLaunched:
            return "Ekran launches"
        case .systemWoke:
            return "the Mac wakes"
        case .displayCountIs(let count):
            return "the number of displays becomes \(count)"
        }
    }

    static func describe(_ action: RuleAction, state: AppState, settings: AppSettings) -> String {
        switch action {
        case .applyPreset(let id):
            return "apply “\(settings.presets.first { $0.id == id }?.name ?? "missing preset")”"
        case .disconnectDisplay(let key): return "disconnect \(name(key, state, settings))"
        case .reconnectDisplay(let key): return "reconnect \(name(key, state, settings))"
        case .reconnectAllDisplays: return "reconnect all displays"
        case .setMainDisplay(let key): return "make \(name(key, state, settings)) main"
        case .connectVirtualScreen(let id): return "connect \(screenName(id, settings))"
        case .disconnectVirtualScreen(let id): return "disconnect \(screenName(id, settings))"
        case .setBrightness(let key, let value):
            return "set \(key.map { name($0, state, settings) } ?? "all displays") to \(value.percentString)"
        case .startPIP(let key): return "start PIP of \(name(key, state, settings))"
        case .mirror(let key, let master): return "mirror \(name(key, state, settings)) to \(name(master, state, settings))"
        case .stopMirroring(let key): return "stop mirroring \(name(key, state, settings))"
        case .enableHiDPIMirror(let key): return "enable HiDPI on \(name(key, state, settings))"
        case .setMode(let key, let spec): return "set \(name(key, state, settings)) to \(spec.label)"
        }
    }

    private static func name(_ key: DisplayKey, _ state: AppState, _ settings: AppSettings) -> String {
        KnownDisplays.name(for: key, state: state, settings: settings)
    }

    private static func screenName(_ id: UUID, _ settings: AppSettings) -> String {
        settings.virtualScreens.first { $0.id == id }.map { "“\($0.name)”" } ?? "a missing virtual screen"
    }
}

// MARK: - Editor sheet

/// Sheet to create or edit an automation rule.
struct RuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var draft: RuleDraft

    init(draft: RuleDraft) {
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                generalSection
                triggerSection
                actionsSection
            }
            .formStyle(.grouped)
            Divider()
            HStack(spacing: 10) {
                Spacer()
                if let problem = draft.validationProblem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.isNew ? "Add Rule" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.validationProblem != nil)
            }
            .padding(16)
        }
        .frame(minWidth: 560, idealWidth: 620, maxWidth: 820, minHeight: 420, idealHeight: 560, maxHeight: 900)
    }

    private var knownDisplays: [KnownDisplay] {
        var extra: [DisplayKey] = []
        if let key = draft.triggerDisplay { extra.append(key) }
        for action in draft.actions {
            if let key = action.display { extra.append(key) }
            if let key = action.master { extra.append(key) }
        }
        return KnownDisplays.list(state: state, settings: store.settings, including: extra)
    }

    private var generalSection: some View {
        Section {
            TextField("Name", text: $draft.name)
            Toggle("Enabled", isOn: $draft.enabled)
        } header: {
            Text(draft.isNew ? "New Rule" : "Rule")
        }
    }

    private var triggerSection: some View {
        Section {
            Picker("When", selection: $draft.trigger) {
                ForEach(TriggerKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            switch draft.trigger {
            case .displayConnected, .displayDisconnected:
                DisplayKeyPicker(title: "Display", selection: $draft.triggerDisplay, nilLabel: "Any display", displays: knownDisplays)
            case .displayCountIs:
                Stepper(value: $draft.triggerCount, in: 0...8) {
                    LabeledContent("Physical displays", value: String(draft.triggerCount))
                }
            case .appLaunched, .systemWoke:
                EmptyView()
            }
            Stepper(value: $draft.delay, in: 0...60, step: 0.5) {
                LabeledContent("Then wait", value: Format.seconds(draft.delay))
            }
        } header: {
            Text("Trigger")
        } footer: {
            SectionFooter("Displays that are not connected right now can still be chosen — they are remembered from your settings and presets. The display count includes physical displays only (virtual screens are not counted).")
        }
    }

    private var actionsSection: some View {
        Section {
            if draft.actions.isEmpty {
                Text("No actions yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach($draft.actions) { $action in
                ActionRow(action: $action,
                          index: draft.actions.firstIndex(where: { $0.id == action.id }) ?? 0,
                          count: draft.actions.count,
                          knownDisplays: knownDisplays,
                          onMove: { offset in move(action.id, by: offset) },
                          onDelete: { draft.actions.removeAll { $0.id == action.id } })
            }
        } header: {
            HStack {
                Text("Actions")
                Spacer()
                Menu {
                    ForEach(ActionKind.allCases) { kind in
                        Button(kind.label) { addAction(kind) }
                    }
                } label: {
                    Label("Add Action", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        } footer: {
            SectionFooter("Actions run from top to bottom. Use the arrows to reorder them.")
        }
    }

    private func addAction(_ kind: ActionKind) {
        var action = ActionDraft(kind: kind)
        if kind.needsDisplay || kind == .setBrightness {
            action.display = kind == .setBrightness ? nil : state.mainVisibleDisplay?.key
        }
        if kind == .applyPreset { action.presetID = store.settings.presets.first?.id }
        if kind == .connectVirtualScreen || kind == .disconnectVirtualScreen {
            action.virtualScreenID = store.settings.virtualScreens.first(where: { !$0.isHiDPIMirrorHelper })?.id
        }
        draft.actions.append(action)
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = draft.actions.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard draft.actions.indices.contains(destination) else { return }
        draft.actions.swapAt(index, destination)
    }

    private func save() {
        guard let rule = draft.makeRule() else { return }
        store.update { settings in
            if let index = settings.rules.firstIndex(where: { $0.id == rule.id }) {
                settings.rules[index] = rule
            } else {
                settings.rules.append(rule)
            }
        }
        SettingsLog.info("\(draft.isNew ? "Added" : "Updated") rule \(rule.name)")
        dismiss()
    }
}

/// One action inside the rule editor.
private struct ActionRow: View {
    @Binding var action: ActionDraft
    let index: Int
    let count: Int
    let knownDisplays: [KnownDisplay]
    let onMove: (Int) -> Void
    let onDelete: () -> Void

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var modeSpecs: [DisplayModeSpec] = []

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(String(index + 1)).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 6) {
                Picker("Action", selection: $action.kind) {
                    ForEach(ActionKind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .labelsHidden()
                .fixedSize()
                parameters
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                Button {
                    onMove(-1)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(index == 0)
                .help("Move up")
                Button {
                    onMove(1)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .disabled(index >= count - 1)
                .help("Move down")
                Button(action: onDelete) {
                    Image(systemName: "trash")
                }
                .help("Remove this action")
            }
            .buttonStyle(.borderless)
            .padding(.top, 3)
        }
        .task(id: ModeSource(kind: action.kind, display: action.display)) {
            loadModes()
        }
    }

    private struct ModeSource: Hashable {
        let kind: ActionKind
        let display: DisplayKey?
    }

    @ViewBuilder private var parameters: some View {
        switch action.kind {
        case .applyPreset:
            Picker("Preset", selection: $action.presetID) {
                Text("Choose a preset").tag(UUID?.none)
                ForEach(store.settings.presets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }
        case .connectVirtualScreen, .disconnectVirtualScreen:
            Picker("Virtual screen", selection: $action.virtualScreenID) {
                Text("Choose a virtual screen").tag(UUID?.none)
                ForEach(store.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }) { screen in
                    Text(screen.name).tag(Optional(screen.id))
                }
            }
        case .setBrightness:
            DisplayKeyPicker(title: "Display", selection: $action.display, nilLabel: "All displays", displays: knownDisplays)
            LabeledContent("Brightness") {
                HStack {
                    Slider(value: $action.brightness, in: 0...1, step: 0.01)
                        .frame(width: 180)
                    Text(action.brightness.percentString)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
        case .mirror:
            DisplayKeyPicker(title: "Display", selection: $action.display, nilLabel: "Choose a display", displays: knownDisplays)
            DisplayKeyPicker(title: "Mirror of", selection: $action.master, nilLabel: "Choose a display", displays: knownDisplays)
        case .setMode:
            DisplayKeyPicker(title: "Display", selection: $action.display, nilLabel: "Choose a display", displays: knownDisplays)
            modePicker
        case .reconnectAllDisplays:
            EmptyView()
        default:
            DisplayKeyPicker(title: "Display", selection: $action.display, nilLabel: "Choose a display", displays: knownDisplays)
        }
    }

    @ViewBuilder private var modePicker: some View {
        if !modeSpecs.isEmpty {
            Picker("Resolution", selection: $action.mode) {
                Text("Choose a resolution").tag(DisplayModeSpec?.none)
                if let mode = action.mode, !modeSpecs.contains(mode) {
                    Text(mode.label).tag(Optional(mode))
                }
                ForEach(modeSpecs, id: \.self) { spec in
                    Text(spec.label).tag(Optional(spec))
                }
            }
        } else {
            ManualModeFields(mode: $action.mode)
            Text(action.display == nil ? "Choose a display first." : "This display is not connected — enter the resolution manually.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loadModes() {
        guard action.kind == .setMode, let key = action.display, let info = state.display(key: key) else {
            modeSpecs = []
            return
        }
        modeSpecs = ModeSpecs.specs(forDisplay: info.id, state: state)
    }
}

/// Width × height, HiDPI and refresh fields for displays that are not connected.
struct ManualModeFields: View {
    @Binding var mode: DisplayModeSpec?

    var body: some View {
        HStack(spacing: 6) {
            TextField("Width", value: intBinding(\.width), format: Format.plainInteger, prompt: Text("Width"))
                .frame(width: 64)
            Text("×")
            TextField("Height", value: intBinding(\.height), format: Format.plainInteger, prompt: Text("Height"))
                .frame(width: 64)
            Toggle("HiDPI", isOn: Binding(
                get: { mode?.hiDPI ?? false },
                set: { value in
                    var spec = mode ?? DisplayModeSpec(width: 0, height: 0, hiDPI: false)
                    spec.hiDPI = value
                    mode = spec
                }
            ))
            .toggleStyle(.checkbox)
            TextField("Hz", value: Binding<Double?>(
                get: { mode?.refreshRate },
                set: { value in
                    var spec = mode ?? DisplayModeSpec(width: 0, height: 0, hiDPI: false)
                    spec.refreshRate = value.flatMap { $0 > 0 ? $0 : nil }
                    mode = spec
                }
            ), format: Format.oneDecimal, prompt: Text("Hz"))
                .frame(width: 50)
        }
        .labelsHidden()
    }

    private func intBinding(_ keyPath: WritableKeyPath<DisplayModeSpec, Int>) -> Binding<Int?> {
        Binding(
            get: {
                guard let mode, mode[keyPath: keyPath] > 0 else { return nil }
                return mode[keyPath: keyPath]
            },
            set: { value in
                var spec = mode ?? DisplayModeSpec(width: 0, height: 0, hiDPI: false)
                spec[keyPath: keyPath] = max(0, value ?? 0)
                mode = spec
            }
        )
    }
}

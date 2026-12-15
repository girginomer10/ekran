import SwiftUI
import AppKit
import EkranCore

/// Advanced: display overrides, command line and URL scheme, maintenance, log viewer and the settings file.
struct AdvancedPane: View {
    @ObservedObject private var store = SettingsStore.shared

    var body: some View {
        Form {
            DisplayOverridesSection()
            CommandLineSection()
            URLSchemeSection()
            MaintenanceSection()
            LogViewerSection()
            settingsFileSection
        }
        .formStyle(.grouped)
    }

    private var settingsFileSection: some View {
        Section {
            LabeledContent("Settings file") {
                Text(store.fileURL.path(percentEncoded: false))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Spacer()
                CopyButton("Copy Path") { store.fileURL.path(percentEncoded: false) }
                Button("Reveal in Finder") {
                    store.saveNow()
                    FinderHelper.reveal(store.fileURL)
                }
            }
        } header: {
            Text("Settings File")
        } footer: {
            SectionFooter("Every setting, preset, rule and virtual screen is stored in this JSON file. Use General › Export Settings to make a backup before editing it by hand; changes made while Ekran is running are overwritten.")
        }
    }
}

// MARK: - Administrator operations

/// Tracks the operations that need the administrator password (display overrides, command line tool). Only one runs
/// at a time; the buttons stay disabled while macOS shows the password prompt — also when the pane is closed and
/// opened again, because this object outlives the views. The automation service never blocks the main thread and
/// calls back on main.
final class AdminOperations: ObservableObject {
    static let shared = AdminOperations()

    enum Kind: Equatable {
        case installOverride(DisplayKey)
        case removeOverride(DisplayKey)
        case installCommandLineTool
    }

    /// The operation waiting for the password prompt / privileged step, if any.
    @Published private(set) var running: Kind?
    /// Incremented whenever an operation finishes (successfully or not), so views re-read their status.
    @Published private(set) var finishedCount = 0

    var isBusy: Bool { running != nil }

    private init() {}

    /// Starts `operation` unless another one is running. A dismissed password prompt (EkranError.isCancellation)
    /// is ignored; other errors are reported with `context`; `onSuccess` runs on success.
    func run(_ kind: Kind, context: String,
             operation: (@escaping (Error?) -> Void) -> Void,
             onSuccess: @escaping () -> Void) {
        guard running == nil else { return }
        running = kind
        operation { [weak self] error in
            MainThread.run {
                guard let self, self.running == kind else { return }
                self.running = nil
                self.finishedCount &+= 1
                guard let error else {
                    onSuccess()
                    return
                }
                if (error as? EkranError)?.isCancellation == true {
                    SettingsLog.info("\(context): cancelled at the password prompt")
                } else {
                    AppState.shared.report(error, context: context)
                }
            }
        }
    }
}

/// "Waiting for the administrator password…" with a spinner.
private struct AdminProgressLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Waiting for the administrator password…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Display overrides

/// Installs system display overrides that add HiDPI "looks like" resolutions natively.
private struct DisplayOverridesSection: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var operations = AdminOperations.shared
    @State private var selectedKey: DisplayKey?
    @State private var status: OverrideStatus?
    @State private var candidates: [ResolutionSize] = []
    @State private var nativeSize: ResolutionSize?
    @State private var customSizes: [ResolutionSize] = []
    @State private var chosen: Set<ResolutionSize> = []
    @State private var customWidth: Int?
    @State private var customHeight: Int?
    @State private var displayName = ""
    @State private var confirmInstall = false
    @State private var confirmRemove = false

    private struct LoadKey: Hashable {
        let id: DisplayID
        /// AdminOperations.finishedCount: re-read the status after an install or remove finished.
        let finished: Int
    }

    private var eligible: [DisplayInfo] {
        state.visibleDisplays.filter { ($0.kind == .external || $0.kind == .builtIn) && !$0.isOwnVirtual }
    }

    private var selected: DisplayInfo? {
        if let selectedKey, let info = eligible.first(where: { $0.key == selectedKey }) { return info }
        return eligible.first(where: { !$0.isBuiltIn }) ?? eligible.first
    }

    var body: some View {
        Section {
            if Services.automation == nil {
                StatusLine(text: "Display overrides are not available.", systemImage: "exclamationmark.triangle.fill", color: .orange)
            } else if let info = selected {
                Picker("Display", selection: Binding(get: { info.key }, set: { selectedKey = $0 })) {
                    ForEach(eligible, id: \.key) { display in
                        Text(state.displayName(display)).tag(display.key)
                    }
                }
                .task(id: LoadKey(id: info.id, finished: operations.finishedCount)) {
                    load(info)
                }
                statusRow
                if !isUnsupported {
                    resolutionGrid
                    customSizeRow
                    TextField("Display name", text: $displayName, prompt: Text("Keep the current name"))
                    actionRow(info)
                }
            } else {
                Text("Connect a physical display to install an override for it.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Display Overrides")
        } footer: {
            SectionFooter("An override is a small system file that tells macOS which scaled HiDPI resolutions a display supports — a native alternative to HiDPI mirroring that works without a virtual screen. Installing or removing one needs an administrator password and takes effect after the display is reconnected or the Mac restarts.")
        }
    }

    // MARK: Rows

    @ViewBuilder private var statusRow: some View {
        switch status {
        case .installed(let path, let resolutions):
            VStack(alignment: .leading, spacing: 4) {
                StatusLine(text: installedSummary(resolutions), systemImage: "checkmark.seal.fill", color: .green)
                HStack(spacing: 6) {
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Reveal") { FinderHelper.reveal(URL(fileURLWithPath: path)) }
                        .controlSize(.small)
                }
                .padding(.leading, 26)
            }
        case .unsupported(let reason):
            StatusLine(text: reason, systemImage: "exclamationmark.triangle.fill", color: .orange)
        case .notInstalled:
            StatusLine(text: "No override installed for this display.", systemImage: "circle.dashed", color: .secondary)
        case nil:
            StatusLine(text: "Checking…", systemImage: "hourglass", color: .secondary)
        }
    }

    private var resolutionGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("HiDPI resolutions (looks like)")
                Spacer()
                Button("All") { chosen = Set(allSizes) }
                    .disabled(allSizes.isEmpty)
                Button("None") { chosen.removeAll() }
                    .disabled(chosen.isEmpty)
            }
            .controlSize(.small)
            if allSizes.isEmpty {
                Text("The native resolution of this display could not be determined. Add sizes manually below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(allSizes) { size in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(size) },
                            set: { isOn in
                                if isOn { chosen.insert(size) } else { chosen.remove(size) }
                            }
                        )) {
                            Text(sizeLabel(size))
                                .monospacedDigit()
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
    }

    private var customSizeRow: some View {
        LabeledContent("Custom size") {
            HStack(spacing: 6) {
                TextField("Width", value: $customWidth, format: Format.plainInteger, prompt: Text("Width"))
                    .frame(width: 70)
                Text("×")
                TextField("Height", value: $customHeight, format: Format.plainInteger, prompt: Text("Height"))
                    .frame(width: 70)
                    .onSubmit(addCustomSize)
                Button("Add", action: addCustomSize)
                    .disabled(customProblem != nil)
            }
            .labelsHidden()
        }
        .help(customProblem ?? "Adds this size to the list above")
    }

    private func actionRow(_ info: DisplayInfo) -> some View {
        HStack {
            if isOverrideOperationRunning {
                AdminProgressLabel()
            } else {
                Text(selectionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isInstalled {
                Button("Remove Override…", role: .destructive) { confirmRemove = true }
                    .disabled(operations.isBusy)
            }
            Button(isInstalled ? "Update Override…" : "Install Override…") { confirmInstall = true }
                .disabled(operations.isBusy || (chosen.isEmpty && trimmedName.isEmpty))
        }
        .confirmationDialog("Install a display override for “\(state.displayName(info))”?", isPresented: $confirmInstall) {
            Button("Install") { install(info) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("macOS asks for an administrator password to write the override to /Library/Displays. The new resolutions appear after you disconnect and reconnect the display or restart the Mac. If the display misbehaves afterwards, remove the override here and restart.")
        }
        .confirmationDialog("Remove the display override for “\(state.displayName(info))”?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { remove(info) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("macOS asks for an administrator password. The display returns to its default resolutions after it is reconnected or the Mac restarts.")
        }
    }

    // MARK: Derived values

    private var allSizes: [ResolutionSize] {
        Array(Set(candidates).union(customSizes)).sorted(by: >)
    }

    private var isInstalled: Bool {
        if case .installed = status { return true }
        return false
    }

    /// An override install/remove is waiting for the administrator password.
    private var isOverrideOperationRunning: Bool {
        switch operations.running {
        case .installOverride, .removeOverride: return true
        case .installCommandLineTool, nil: return false
        }
    }

    private var isUnsupported: Bool {
        if case .unsupported = status { return true }
        return false
    }

    private var trimmedName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectionSummary: String {
        switch chosen.count {
        case 0: return "No resolutions selected"
        case 1: return "1 resolution selected"
        default: return "\(chosen.count) resolutions selected"
        }
    }

    private var customProblem: String? {
        guard let customWidth, let customHeight else { return "Enter a width and a height." }
        guard (320...8192).contains(customWidth), (320...8192).contains(customHeight) else {
            return "Width and height must be between 320 and 8192."
        }
        return nil
    }

    private func sizeLabel(_ size: ResolutionSize) -> String {
        var label = size.label
        if size == nativeSize { label += " (native)" }
        if customSizes.contains(size) && !candidates.contains(size) { label += " (custom)" }
        return label
    }

    private func installedSummary(_ resolutions: [ResolutionSize]) -> String {
        switch resolutions.count {
        case 0: return "Override installed (no extra resolutions)"
        case 1: return "Override installed with 1 HiDPI resolution"
        default: return "Override installed with \(resolutions.count) HiDPI resolutions"
        }
    }

    // MARK: Actions

    private func load(_ info: DisplayInfo) {
        let current = Services.automation?.overrideStatus(for: info.id)
        status = current
        let modes = Services.display?.modes(for: info.id, includeHidden: false) ?? []
        nativeSize = ResolutionCatalog.nativeResolution(modes: modes, info: info)
        candidates = nativeSize.map { ResolutionCatalog.lookAlike(native: $0) } ?? []
        if case .installed(_, let resolutions) = current {
            chosen = Set(resolutions)
            customSizes = resolutions.filter { !candidates.contains($0) }
        } else {
            chosen = []
            customSizes = []
        }
        displayName = ""
    }

    private func addCustomSize() {
        guard customProblem == nil, let customWidth, let customHeight else { return }
        let size = ResolutionSize(width: customWidth, height: customHeight)
        if !candidates.contains(size) && !customSizes.contains(size) { customSizes.append(size) }
        chosen.insert(size)
        self.customWidth = nil
        self.customHeight = nil
    }

    /// Installs (or updates) the override. The password prompt runs without blocking the app; the status is re-read
    /// when the operation finishes (AdminOperations.finishedCount is part of the load key).
    private func install(_ info: DisplayInfo) {
        guard let automation = Services.automation else {
            UIAction.fail("Install display override", "Display overrides are not available.")
            return
        }
        let options = OverrideOptions(hiDPIResolutions: chosen.sorted(by: >), displayName: trimmedName.isEmpty ? nil : trimmedName)
        let id = info.id
        let systemName = info.name
        let name = state.displayName(info)
        operations.run(.installOverride(info.key), context: "Install display override") { completion in
            automation.installOverride(for: id, options: options, completion: completion)
        } onSuccess: {
            SettingsLog.info("Installed display override for \(systemName) (\(options.hiDPIResolutions.count) resolutions)")
            AppState.shared.notify("Override installed. Reconnect “\(name)” or restart your Mac to use it.")
        }
    }

    private func remove(_ info: DisplayInfo) {
        guard let automation = Services.automation else {
            UIAction.fail("Remove display override", "Display overrides are not available.")
            return
        }
        let id = info.id
        let systemName = info.name
        let name = state.displayName(info)
        operations.run(.removeOverride(info.key), context: "Remove display override") { completion in
            automation.removeOverride(for: id, completion: completion)
        } onSuccess: {
            SettingsLog.info("Removed display override for \(systemName)")
            AppState.shared.notify("Override removed. Reconnect “\(name)” or restart your Mac.")
        }
    }
}

// MARK: - Command line and URL scheme

private struct CommandExample: Identifiable {
    let command: String
    let explanation: String
    var id: String { command }
}

private struct CommandExampleRow: View {
    let example: CommandExample

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(example.command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Text(example.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            CopyButton { example.command }
                .buttonStyle(.borderless)
        }
    }
}

private struct CommandLineSection: View {
    @ObservedObject private var operations = AdminOperations.shared
    @State private var installed = false
    @State private var showMore = false

    private static let primary: [CommandExample] = [
        CommandExample(command: "ekran list", explanation: "Lists displays with their IDs, modes and brightness."),
        CommandExample(command: "ekran set --display=main --brightness=60", explanation: "Sets the brightness of the main display to 60%."),
        CommandExample(command: "ekran toggle hidpi --display=mouse", explanation: "Turns HiDPI on or off for the display under the pointer."),
    ]

    private static let more: [CommandExample] = [
        CommandExample(command: "ekran get brightness --display=builtin", explanation: "Prints the brightness of the built-in display."),
        CommandExample(command: "ekran set --display=main --resolution=1920x1080@60h", explanation: "Switches to 1920 × 1080 HiDPI at 60 Hz (omit h for a 1x mode)."),
        CommandExample(command: "ekran set --display=main --input=0x11", explanation: "Switches the monitor input to HDMI 1 over DDC."),
        CommandExample(command: "ekran set --display=main --contrast=70 --volume=30", explanation: "Sets hardware contrast and volume over DDC."),
        CommandExample(command: "ekran main --display=builtin", explanation: "Makes the built-in display the main display."),
        CommandExample(command: "ekran mirror --display=builtin --of=main", explanation: "Mirrors the built-in display to the main display (omit --of to stop)."),
        CommandExample(command: "ekran disconnect --display=builtin", explanation: "Soft-disconnects a display; ekran connect brings it back."),
        CommandExample(command: "ekran preset apply --name=Desk", explanation: "Applies the preset named Desk."),
        CommandExample(command: "ekran virtual toggle --name=Studio", explanation: "Connects or disconnects the virtual screen named Studio."),
        CommandExample(command: "ekran pip start --display=builtin", explanation: "Shows the built-in display in a Picture in Picture window."),
        CommandExample(command: "ekran identify", explanation: "Shows each display's name on its screen."),
        CommandExample(command: "ekran help", explanation: "Prints every command and option."),
    ]

    var body: some View {
        Section {
            HStack {
                if operations.running == .installCommandLineTool {
                    AdminProgressLabel()
                } else if installed {
                    StatusLine(text: "Installed as /usr/local/bin/ekran", systemImage: "checkmark.circle.fill", color: .green)
                } else {
                    StatusLine(text: "Not installed", systemImage: "terminal", color: .secondary)
                }
                Spacer()
                Button(installed ? "Reinstall" : "Install Command Line Tool", action: install)
                    .disabled(Services.automation == nil || operations.isBusy)
            }
            .onAppear(perform: refresh)
            .onChange(of: operations.finishedCount) { refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refresh()
            }
            ForEach(Self.primary) { example in
                CommandExampleRow(example: example)
            }
            DisclosureGroup("More examples", isExpanded: $showMore) {
                ForEach(Self.more) { example in
                    CommandExampleRow(example: example)
                }
            }
        } header: {
            Text("Command Line")
        } footer: {
            SectionFooter("The ekran command talks to the running app (and starts it when needed). Installing it needs an administrator password. --display accepts main, builtin, mouse, a display ID, part of a display name or a display key.")
        }
    }

    private func refresh() {
        installed = Services.automation?.commandLineToolInstalled ?? false
    }

    /// Installs the tool behind the administrator prompt without blocking the app; the status is re-read when the
    /// operation finishes (see `onChange(of: operations.finishedCount)`).
    private func install() {
        guard let automation = Services.automation else {
            UIAction.fail("Install command line tool", "Automation is not available.")
            return
        }
        operations.run(.installCommandLineTool, context: "Install command line tool") { completion in
            automation.installCommandLineTool(completion: completion)
        } onSuccess: {
            SettingsLog.info("Installed the command line tool")
            AppState.shared.notify("Command line tool installed. Try “ekran list” in Terminal.")
        }
    }
}

private struct URLSchemeSection: View {
    private static let examples: [CommandExample] = [
        CommandExample(command: "ekran://set?display=main&brightness=60", explanation: "Sets the brightness of the main display to 60%."),
        CommandExample(command: "ekran://preset/apply?name=Desk", explanation: "Applies the preset named Desk."),
        CommandExample(command: "ekran://settings?tab=displays", explanation: "Opens these settings on the Displays tab."),
        CommandExample(command: "ekran://toggle/hidpi?display=mouse", explanation: "Turns HiDPI on or off for the display under the pointer."),
        CommandExample(command: "ekran://virtual/toggle?name=Studio", explanation: "Connects or disconnects the virtual screen named Studio."),
    ]

    var body: some View {
        Section {
            ForEach(Self.examples) { example in
                CommandExampleRow(example: example)
            }
        } header: {
            Text("URL Scheme")
        } footer: {
            SectionFooter("Every command-line verb also works as a URL: ekran://<command>/<arguments>?option=value. Use these links in Shortcuts, Stream Deck, Raycast, Alfred or any launcher that can open URLs. Links that change displays ask for confirmation first unless General › Links allows them to run without asking.")
        }
    }
}

// MARK: - Maintenance

private struct MaintenanceSection: View {
    var body: some View {
        Section {
            row("Reconnect all displays",
                "Turns every display Ekran disconnected back on.",
                button: "Reconnect") {
                guard let display = Services.display else { return unavailable("Reconnect all displays") }
                display.reconnectAll()
                done("Reconnecting all displays")
            }
            row("Restore system colors",
                "Removes Ekran's gamma and overlay adjustments and restores the ColorSync settings.",
                button: "Restore") {
                guard let color = Services.color else { return unavailable("Restore system colors") }
                color.restoreSystemColors()
                done("System colors restored")
            }
            row("Re-apply color adjustments",
                "Applies the saved color, gamma and software dimming settings again.",
                button: "Re-apply") {
                guard let color = Services.color else { return unavailable("Re-apply color adjustments") }
                color.reapplyAll()
                done("Color adjustments re-applied")
            }
            row("Rescan DDC",
                "Searches again for displays that accept hardware (DDC/CI) control.",
                button: "Rescan") {
                guard let ddc = Services.ddc else { return unavailable("Rescan DDC") }
                ddc.rescan()
                Services.brightness?.refreshAll()
                done("Rescanning DDC displays")
            }
            row("Refresh displays",
                "Re-reads the display list, modes and brightness controls.",
                button: "Refresh") {
                guard let display = Services.display else { return unavailable("Refresh displays") }
                display.refresh()
                Services.brightness?.refreshAll()
                done("Displays refreshed")
            }
            row("Identify displays",
                "Shows each display's name on its screen for a few seconds.",
                button: "Identify") {
                guard let display = Services.display else { return unavailable("Identify displays") }
                display.identifyDisplays(duration: 3)
            }
        } header: {
            Text("Maintenance")
        } footer: {
            SectionFooter("Use these when a display looks wrong after sleep, a dock reconnect or another app changed its settings.")
        }
    }

    private func row(_ title: String, _ detail: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action)
        }
    }

    private func unavailable(_ context: String) {
        UIAction.fail(context, "This feature is not available.")
    }

    private func done(_ message: String) {
        SettingsLog.info(message)
        AppState.shared.notify(message)
    }
}

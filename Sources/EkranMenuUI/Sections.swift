import SwiftUI
import EkranCore

// MARK: - Displays

/// The display cards, skipping displays hidden in the menu (with a way to bring them back), led by the
/// optional "All Displays" brightness slider.
struct DisplaysSection: View {
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }
    private var store: SettingsStore { .shared }

    var body: some View {
        let all = state.visibleDisplays
        let shown = all.filter { store.settings.displays[$0.key]?.hiddenInMenu != true }
        let hiddenCount = all.count - shown.count
        // Which displays can control brightness is part of MenuObserver's feed (control capabilities).
        let showsCombinedSlider = store.settings.general.menuShowsCombinedSlider && CombinedBrightnessCard.isAvailable(in: state)

        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: all.count == 1 ? "Display" : "Displays") {
                if hiddenCount > 0 {
                    Button {
                        MenuActions.showAllHiddenDisplays()
                    } label: {
                        Label(hiddenCount == 1 ? "1 hidden" : "\(hiddenCount) hidden", systemImage: "eye")
                    }
                    .buttonStyle(PillButtonStyle())
                    .help("Show displays you hid from this menu")
                }
            }
            if showsCombinedSlider {
                CombinedBrightnessCard()
            }
            if shown.isEmpty {
                MenuCard {
                    if all.isEmpty {
                        EmptyHint(symbol: "display", title: "Looking for displays…",
                                  message: "Displays appear here as soon as macOS reports them.")
                    } else {
                        EmptyHint(symbol: "eye.slash", title: "All displays are hidden from this menu",
                                  message: "Use the button above to show them again.")
                    }
                }
            } else {
                ForEach(shown) { info in
                    DisplayCard(info: info, generation: generation)
                }
            }
        }
    }
}

// MARK: - Disconnected displays

struct DisconnectedSection: View {
    /// Changes each time the popover opens, so the relative "Disconnected … ago" times are re-rendered.
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let displays = state.disconnectedDisplays
        if !displays.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "Disconnected") {
                    Button("Reconnect All") { MenuActions.reconnectAll() }
                        .buttonStyle(PillButtonStyle())
                        .help("Reconnect every display Ekran disconnected")
                }
                MenuCard(spacing: 6, padding: 10) {
                    ForEach(displays) { display in
                        HStack(spacing: 10) {
                            Image(systemName: "display")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(display.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text("Disconnected \(MenuFormat.relative(display.disconnectedAt))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button("Reconnect") { MenuActions.reconnect(display) }
                                .buttonStyle(PillButtonStyle(prominent: true))
                        }
                        .padding(.vertical, 2)
                        .hoverHighlight()
                    }
                }
            }
        }
    }
}

// MARK: - Virtual screens

struct VirtualScreensSection: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var store: SettingsStore { .shared }

    var body: some View {
        let configs = store.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Virtual Screens") {
                AddVirtualScreenMenu()
            }
            MenuCard(spacing: 6, padding: 10) {
                if configs.isEmpty {
                    EmptyHint(symbol: "rectangle.dashed", title: "No virtual screens",
                              message: "Add one with + to extend your desktop, or to stream and share a custom-sized screen.")
                } else {
                    ForEach(configs) { config in
                        VirtualScreenRow(config: config)
                    }
                }
            }
        }
    }
}

private struct AddVirtualScreenMenu: View {
    var body: some View {
        Menu {
            Section("New Virtual Screen") {
                ForEach(VirtualScreenConfig.templates) { template in
                    Button {
                        MenuActions.addVirtualScreen(from: template)
                    } label: {
                        Label(template.name, systemImage: "plus.rectangle.on.rectangle")
                    }
                }
            }
            Divider()
            Button {
                MenuActions.openSettings(tab: .virtualScreens)
            } label: {
                Label("Manage…", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .font(.system(size: 11, weight: .semibold))
        .fixedSize()
        .help("Add a virtual screen")
        .accessibilityLabel("Add a virtual screen")
    }
}

private struct VirtualScreenRow: View {
    let config: VirtualScreenConfig
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let displayID = state.connectedVirtualScreens[config.id]
        let connected = displayID != nil
        HStack(spacing: 10) {
            Image(systemName: "rectangle.dashed")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(connected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(config.name)
                    .font(.callout)
                    .lineLimit(1)
                Text(caption(displayID: displayID))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            Spacer(minLength: 4)
            Toggle("Connected", isOn: Binding(get: { connected }, set: { MenuActions.setVirtualScreen(config, connected: $0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(connected ? "Disconnect “\(config.name)”" : "Connect “\(config.name)”")
                .accessibilityLabel(config.name)
        }
        .padding(.vertical, 2)
        .hoverHighlight()
        .contextMenu {
            Button(connected ? "Disconnect" : "Connect") { MenuActions.setVirtualScreen(config, connected: !connected) }
            Button("Virtual Screen Settings…") { MenuActions.openSettings(tab: .virtualScreens) }
        }
    }

    private func caption(displayID: DisplayID?) -> String {
        if let displayID, let mode = state.display(displayID)?.currentMode ?? MenuDataCache.shared.currentMode(for: displayID) {
            return "On · " + MenuFormat.modeSummary(mode, includeHiDPI: true)
        }
        let width = config.defaultWidth ?? config.maxWidth
        let height = config.defaultHeight ?? config.maxHeight
        var text = "\(width) × \(height)"
        if config.hiDPI { text += " HiDPI" }
        return text + " · \(config.aspectLabel)"
    }
}

// MARK: - Picture in Picture

struct PIPSection: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let sessions = state.streamSessions
        let hasPermission = state.permissions.screenRecording || Services.stream?.hasScreenCapturePermission == true
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Picture in Picture") {
                NewPIPMenu()
            }
            if !hasPermission {
                NoticeBanner(symbol: "rectangle.dashed.badge.record", tint: .orange,
                             message: "Picture in Picture needs Screen Recording permission.") {
                    Button("Allow…") { MenuActions.requestScreenRecording() }
                        .buttonStyle(PillButtonStyle(prominent: true))
                }
            }
            MenuCard(spacing: 6, padding: 10) {
                if sessions.isEmpty {
                    EmptyHint(symbol: "pip", title: "No active windows",
                              message: "Show a display or a single window in a floating window, or stream a display onto another display.")
                } else {
                    ForEach(sessions) { session in
                        StreamSessionRow(session: session)
                    }
                    if sessions.count > 1 {
                        HStack {
                            Spacer()
                            Button("Stop All") { MenuActions.stopAllSessions() }
                                .buttonStyle(PillButtonStyle())
                        }
                    }
                }
            }
        }
    }
}

private struct NewPIPMenu: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let displays = state.visibleDisplays
        Menu {
            Section("Show in a Floating Window") {
                ForEach(displays) { info in
                    Button {
                        MenuActions.startPIP(info)
                    } label: {
                        Label(state.displayName(info), systemImage: info.kind.symbolName)
                    }
                }
                Divider()
                Button {
                    MenuActions.pickWindowForPIP()
                } label: {
                    Label("Window…", systemImage: "macwindow")
                }
                .help("Pick a single window to show in a floating window")
            }
        } label: {
            Label("New PIP", systemImage: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .font(.system(size: 11, weight: .medium))
        .fixedSize()
        .disabled(displays.isEmpty)
        .help("Open a Picture in Picture window of a display or of a single window")
    }
}

/// A running PIP window (of a display or of a single window) or a full-screen stream. PIP windows get live
/// controls for click-through (the way back once the window ignores clicks), always on top and opacity.
private struct StreamSessionRow: View {
    let session: StreamSessionInfo
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(session.isRunning ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    title
                        .font(.callout)
                    if let error = session.error, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    } else {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 4)
                IconButton(symbol: "xmark.circle.fill", help: stopHelp, size: 22, symbolSize: 13) {
                    MenuActions.stopSession(session.id)
                }
            }
            if showsWindowControls {
                PIPSessionControls(session: session)
                    .padding(.leading, 32)
            }
        }
        .padding(.vertical, 2)
        .hoverHighlight()
        .contextMenu {
            if showsWindowControls {
                Toggle("Click-Through", isOn: Binding(get: { session.options.clickThrough },
                                                      set: { MenuActions.setClickThrough($0, for: session) }))
                Toggle("Always on Top", isOn: Binding(get: { session.options.alwaysOnTop },
                                                      set: { MenuActions.setAlwaysOnTop($0, for: session) }))
                Menu("Opacity") {
                    OpacityChoices(session: session)
                }
                Divider()
            }
            Button(stopTitle) { MenuActions.stopSession(session.id) }
        }
    }

    /// Window options apply to floating windows only, and only while the window exists: also while it is still
    /// connecting, so Click-Through can be turned off before the first frame arrives.
    private var showsWindowControls: Bool { session.isPIP && session.isLive }

    private var symbol: String {
        if session.isWindowSession { return "macwindow" }
        return session.isPIP ? "pip" : MenuSymbol.stream
    }

    /// Context menu item (title case) and button tooltip (sentence case).
    private var stopTitle: String { session.isPIP ? "Close Window" : "Stop Streaming" }
    private var stopHelp: String { session.isPIP ? "Close this window" : "Stop streaming" }

    @ViewBuilder
    private var title: some View {
        if session.isWindowSession {
            Text(session.sourceTitle ?? "Window")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.sourceTitle ?? "Window")
        } else if let target = session.targetDisplayID {
            HStack(spacing: 4) {
                Text(displayName(session.sourceDisplayID))
                    .lineLimit(1)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                Text(displayName(target))
                    .lineLimit(1)
            }
        } else {
            Text(displayName(session.sourceDisplayID))
                .lineLimit(1)
        }
    }

    /// Sessions record the capture source (a HiDPI helper for a HiDPI panel): name the panel the user knows.
    private func displayName(_ id: DisplayID) -> String {
        state.displayName(state.physicalDisplay(for: id))
    }

    private var status: String {
        guard session.isRunning else { return session.isLive ? "Starting…" : "Stopped" }
        let rate: String
        if let fps = session.measuredFPS, fps > 0 {
            rate = "\(Int(fps.rounded())) fps of \(session.options.frameRate)"
        } else {
            rate = "Up to \(session.options.frameRate) fps"
        }
        guard session.isPIP else { return rate }
        return (session.isWindowSession ? "Window" : "Floating window") + " · " + rate
    }
}

/// Click-through, always-on-top and opacity controls of a running PIP window (applied live through
/// StreamServicing.updateOptions).
private struct PIPSessionControls: View {
    let session: StreamSessionInfo

    var body: some View {
        let options = session.options
        HStack(spacing: 6) {
            Button {
                MenuActions.setClickThrough(!options.clickThrough, for: session)
            } label: {
                Label("Click-Through", systemImage: "cursorarrow.click")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(PillButtonStyle(prominent: options.clickThrough))
            .help(options.clickThrough
                ? "Clicks pass through this window to what is behind it. Click to make the window respond to the mouse again."
                : "Let clicks pass through this window to what is behind it")
            .accessibilityValue(options.clickThrough ? "On" : "Off")

            Button {
                MenuActions.setAlwaysOnTop(!options.alwaysOnTop, for: session)
            } label: {
                Label("On Top", systemImage: options.alwaysOnTop ? "pin.fill" : "pin")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(PillButtonStyle(prominent: options.alwaysOnTop))
            .help(options.alwaysOnTop ? "Let other windows cover this window" : "Keep this window above other windows")
            .accessibilityValue(options.alwaysOnTop ? "On" : "Off")

            HStack(spacing: 3) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Menu {
                    OpacityChoices(session: session)
                } label: {
                    Text(MenuFormat.percent(options.opacity))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
            }
            .help("Window opacity")
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Opacity")

            Spacer(minLength: 0)
        }
    }
}

/// Opacity presets of a PIP window (the same steps as the window's own menu), plus the current value when it
/// was set to something else (e.g. in Settings).
private struct OpacityChoices: View {
    let session: StreamSessionInfo

    private static let presets: [Double] = [1.0, 0.8, 0.6, 0.4]

    var body: some View {
        let current = session.options.opacity
        ForEach(Self.choices(current: current), id: \.self) { value in
            Toggle(isOn: Binding(get: { abs(current - value) < 0.005 }, set: { _ in
                MenuActions.setOpacity(value, for: session)
            })) {
                Text(MenuFormat.percent(value))
            }
        }
    }

    private static func choices(current: Double) -> [Double] {
        var values = presets
        if !values.contains(where: { abs($0 - current) < 0.005 }) { values.append(current) }
        return values.sorted(by: >)
    }
}

// MARK: - Sidecar

struct SidecarSection: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }
    /// Device ID → token of the connect/disconnect request in flight.
    @State private var busy: [String: UUID] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Sidecar")
            MenuCard(spacing: 6, padding: 10) {
                if state.sidecarDevices.isEmpty {
                    EmptyHint(symbol: "ipad.landscape", title: "No iPad nearby",
                              message: "Sign in to the same Apple Account on your iPad and keep it nearby with Wi-Fi and Bluetooth on.")
                }
                ForEach(state.sidecarDevices) { device in
                    HStack(spacing: 10) {
                        Image(systemName: "ipad.landscape")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(device.isConnected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(device.isConnected ? "Connected" : (device.model ?? "iPad"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if busy[device.id] != nil {
                            ProgressView()
                                .controlSize(.small)
                                .frame(height: 18)
                        } else {
                            Button(device.isConnected ? "Disconnect" : "Connect") {
                                toggle(device)
                            }
                            .buttonStyle(PillButtonStyle(prominent: !device.isConnected))
                        }
                    }
                    .padding(.vertical, 2)
                    .hoverHighlight()
                }
            }
        }
    }

    /// Longest time the spinner is shown if the system never calls back.
    private static let busyTimeout: TimeInterval = 30

    private func toggle(_ device: SidecarDeviceInfo) {
        let id = device.id
        let token = UUID()
        busy[id] = token
        MenuActions.setSidecar(device, connected: !device.isConnected) {
            if busy[id] == token { busy[id] = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyTimeout) {
            if busy[id] == token { busy[id] = nil }
        }
    }
}

// MARK: - Presets

struct PresetsSection: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var store: SettingsStore { .shared }
    @State private var isNaming = false
    @State private var draftName = ""
    @State private var appliedID: UUID?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let presets = store.settings.presets
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Presets")
            MenuCard(spacing: 8, padding: 10) {
                if presets.isEmpty && !isNaming {
                    EmptyHint(symbol: "square.stack.3d.up", title: "No presets yet",
                              message: "Save the current resolutions, arrangement and brightness to restore them in one click.")
                }
                if !presets.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(presets) { preset in
                            presetButton(preset)
                        }
                    }
                }
                if isNaming {
                    namingRow
                } else {
                    Button {
                        beginNaming()
                    } label: {
                        Label("Save Current…", systemImage: "plus")
                    }
                    .buttonStyle(PillButtonStyle())
                    .help("Save the current display configuration as a preset")
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: isNaming)
    }

    private func presetButton(_ preset: ConfigurationPreset) -> some View {
        let applied = appliedID == preset.id
        return Button {
            apply(preset)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: applied ? "checkmark" : "square.stack.3d.up")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(preset.name)
                    .lineLimit(1)
                    .frame(maxWidth: 140, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(PillButtonStyle(prominent: applied))
        .help("Apply “\(preset.name)”")
        .contextMenu {
            Button("Apply") { apply(preset) }
            Button("Delete") { MenuActions.deletePreset(preset) }
        }
    }

    private var namingRow: some View {
        HStack(spacing: 6) {
            TextField(MenuActions.defaultPresetName(), text: $draftName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($fieldFocused)
                .onSubmit(save)
                .onExitCommand(perform: cancelNaming)
            Button("Save", action: save)
                .buttonStyle(PillButtonStyle(prominent: true))
            IconButton(symbol: "xmark", help: "Cancel", size: 20, symbolSize: 10, action: cancelNaming)
        }
    }

    private func beginNaming() {
        draftName = ""
        isNaming = true
        DispatchQueue.main.async { fieldFocused = true }
    }

    private func cancelNaming() {
        isNaming = false
        fieldFocused = false
        draftName = ""
    }

    private func save() {
        guard MenuActions.savePreset(named: draftName) != nil else { return }
        cancelNaming()
    }

    private func apply(_ preset: ConfigurationPreset) {
        MenuActions.applyPreset(preset)
        appliedID = preset.id
        let id = preset.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if appliedID == id { appliedID = nil }
        }
    }
}

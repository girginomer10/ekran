import SwiftUI
import EkranCore

/// Displays › Overview: name, menu visibility, main display, disconnect, arrangement and information.
struct DisplayOverviewTab: View {
    let info: DisplayInfo
    let refreshTick: Int

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var infoRows: [InfoRow] = []
    @State private var confirmDisconnect = false

    var body: some View {
        Form {
            identitySection
            arrangementSection
            informationSection
        }
        .formStyle(.grouped)
        .task(id: "\(info.id)-\(refreshTick)") {
            infoRows = Services.display?.infoRows(for: info.id) ?? []
        }
        .confirmationDialog("Disconnect “\(state.displayName(info))”?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive, action: disconnect)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(disconnectMessage)
        }
    }

    // MARK: Identity

    private var identitySection: some View {
        Section {
            TextField("Name", text: aliasBinding, prompt: Text(info.name))
            Toggle("Hide in menu", isOn: store.displayBinding(info.key, \.hiddenInMenu))
            LabeledContent("Main display") {
                if state.isEffectivelyMain(info) {
                    StatusLine(text: "This is the main display", systemImage: "menubar.rectangle", color: .accentColor)
                        .foregroundStyle(.secondary)
                } else {
                    Button("Set as Main", action: setMain)
                }
            }
            Toggle(isOn: blackoutBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blackout")
                    Text(isBlackedOut ? "The display shows black until you turn this off" : "Turns the picture black without disconnecting the display")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(blackoutBlockReason != nil)
            .help(blackoutBlockReason ?? (isBlackedOut ? "Show the picture again" : "Cover this display with black"))
            HStack {
                Button {
                    Services.display?.identifyDisplays(duration: 3)
                } label: {
                    Label("Identify Displays", systemImage: "number.square")
                }
                Spacer()
                Button(role: .destructive) {
                    confirmDisconnect = true
                } label: {
                    Label("Disconnect…", systemImage: "eject")
                }
                .disabled(disconnectBlockReason != nil)
                .help(disconnectBlockReason ?? disconnectHelp)
            }
        } header: {
            Text("Display")
        } footer: {
            SectionFooter("The name is used throughout Ekran — menu, OSD, presets and the command line (\(info.kind.label), system name “\(info.name)”). The main display holds the menu bar and the Dock. Blackout keeps the display connected, so windows stay where they are.")
        }
    }

    private var aliasBinding: Binding<String> {
        Binding(
            get: { store.displaySettings(for: info.key).alias ?? "" },
            set: { text in
                let alias: String? = text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : text
                guard store.displaySettings(for: info.key).alias != alias else { return }
                store.updateDisplay(info.key) { $0.alias = alias }
            }
        )
    }

    // MARK: Blackout

    private var isBlackedOut: Bool { state.blackedOut.contains(info.id) }

    /// Why the blackout switch is disabled (turning a blackout off is always allowed).
    private var blackoutBlockReason: String? {
        guard let color = Services.color else { return "Blackout is not available." }
        return isBlackedOut ? nil : color.blackoutBlockReason(for: info.id)
    }

    private var blackoutBinding: Binding<Bool> {
        Binding(
            get: { isBlackedOut },
            set: { enabled in
                guard enabled != isBlackedOut, let color = Services.color else { return }
                if enabled, let reason = color.blackoutBlockReason(for: info.id) {
                    UIAction.fail("Blackout \(state.displayName(info))", reason)
                    return
                }
                color.setBlackout(enabled, for: info.id)
                SettingsLog.info("Blackout \(enabled ? "on" : "off") for \(state.displayName(info))")
            }
        )
    }

    // MARK: Main display & disconnect

    /// The shared disconnect rule (menu, Settings, automation and the display service use the same one).
    private var disconnectBlockReason: String? {
        state.disconnectBlockReason(for: info.id)
    }

    private var disconnectHelp: String {
        state.isOwnVirtualScreen(info.id) ? "Disconnect this virtual screen" : "Turn this display off in software"
    }

    private var disconnectMessage: String {
        if state.isOwnVirtualScreen(info.id) {
            return "The virtual screen is disconnected and its windows move to the remaining displays. Turn it on again in Settings › Virtual Screens or the Ekran menu."
        }
        var text = "The display is turned off in software and windows move to the remaining displays. Reconnect it from the top of this pane, the Ekran menu, or Advanced › Maintenance. Displays are reconnected automatically when Ekran quits if that safety option is on."
        if state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id) {
            text += " HiDPI rendering is turned off first and comes back when the display is reconnected."
        }
        return text
    }

    private func setMain() {
        let target = state.arrangementTarget(for: info.id)
        UIAction.run("Set main display") {
            try Services.display?.setMainDisplay(target)
        }
        SettingsLog.info("Set main display: \(state.displayName(info))")
    }

    /// The display service routes Ekran's own virtual screens and HiDPI-mirrored panels itself and enforces the
    /// shared disconnect rule (it throws with the same reason the button shows).
    private func disconnect() {
        let name = state.displayName(info)
        UIAction.run("Disconnect \(name)") {
            guard let service = Services.display else { throw EkranError("The display service is not available.") }
            try service.disconnect(info.id)
        }
        SettingsLog.info("Disconnect requested for \(name)")
    }

    // MARK: Arrangement

    private var arrangementSection: some View {
        Section {
            ArrangementCanvas(displays: arrangedDisplays, selectedKey: info.key,
                              onSelect: { key in if state.settingsDisplay != key { state.settingsDisplay = key } },
                              onCommit: commitArrangement)
        } header: {
            Text("Arrangement")
        } footer: {
            SectionFooter("Drag displays to rearrange them; on release a display snaps to the nearest edge of its neighbour. The white bar marks the main display. Mirrored displays are drawn as one.")
        }
    }

    private var arrangedDisplays: [ArrangedDisplay] {
        var result: [ArrangedDisplay] = []
        for display in state.visibleDisplays {
            // A display mirroring another (user-visible) display is drawn as part of its master.
            if state.userMirrorMaster(of: display) != nil { continue }
            let target = state.arrangementTarget(for: display.id)
            let rect = state.display(target)?.bounds ?? display.bounds
            let mirroredBy = state.mirrors(of: display.id)
                .filter { $0.id != display.id }
                .map { state.displayName($0) }
            result.append(ArrangedDisplay(id: target, key: display.key, name: state.displayName(display),
                                          detail: state.modeSummary(of: display), rect: rect,
                                          isMain: state.isEffectivelyMain(display), mirroredBy: mirroredBy))
        }
        return result
    }

    private func commitArrangement(_ origins: [DisplayID: CGPoint]) {
        UIAction.run("Arrange displays") {
            try Services.display?.setOrigins(origins)
        }
        let description = origins.map { "\($0.key) → (\(Int($0.value.x)), \(Int($0.value.y)))" }.joined(separator: ", ")
        SettingsLog.info("Arrangement changed: \(description)")
    }

    // MARK: Information

    private var informationSection: some View {
        Section {
            if infoRows.isEmpty {
                Text("No information available for this display.")
                    .foregroundStyle(.secondary)
            } else {
                InfoGrid(rows: infoRows)
            }
        } header: {
            HStack {
                Text("Information")
                Spacer()
                if !infoRows.isEmpty {
                    CopyButton("Copy All") {
                        infoRows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        } footer: {
            SectionFooter("Click a value to copy it.")
        }
    }
}

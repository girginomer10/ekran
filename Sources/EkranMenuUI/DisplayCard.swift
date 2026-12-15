import SwiftUI
import EkranCore

/// One card per online display: identity and status, brightness, extra DDC controls, resolution and
/// quick toggles. A display mirroring another one shows only its mirror status and brightness.
/// While a risky mode waits for confirmation, a "Keep this resolution?" prompt sits under the title.
struct DisplayCard: View {
    let info: DisplayInfo
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }
    private var store: SettingsStore { .shared }
    @State private var showsMore = false

    var body: some View {
        let general = store.settings.general
        // Capabilities only (not live values): the card is not re-evaluated on every brightness tick.
        let capabilities = ControlCapabilities(state.control(info.id))
        let showsBrightness = general.menuShowsBrightness && capabilities.hasBrightness
        let master = DisplayRules.userMirrorMaster(of: info, state: state)
        let pendingMode = DisplayRules.pendingModeChange(for: info, state: state)

        MenuCard(spacing: 11) {
            DisplayTitleRow(info: info, generation: generation)
            if let pendingMode {
                PendingModeBanner(change: pendingMode)
                    .id(pendingMode.id)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let master {
                MirrorStatusRow(info: info, masterID: master)
                if showsBrightness { BrightnessRow(info: info) }
            } else {
                if showsBrightness { BrightnessRow(info: info) }
                if capabilities.hasExtras {
                    MoreControlsDisclosure(info: info, capabilities: capabilities, isExpanded: $showsMore)
                }
                if general.menuShowsResolutions {
                    ResolutionControls(info: info, generation: generation)
                }
                if general.menuShowsQuickToggles {
                    QuickToggleRow(info: info)
                }
            }
        }
        .animation(.snappy(duration: 0.22), value: showsMore)
        .animation(.snappy(duration: 0.22), value: master)
        .animation(.snappy(duration: 0.22), value: pendingMode?.id)
        .contextMenu {
            DisplayActionsMenuContent(info: info)
        }
    }
}

// MARK: - Title row

struct DisplayTitleRow: View {
    let info: DisplayInfo
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let name = state.displayName(info)
        HStack(alignment: .top, spacing: 10) {
            DisplayGlyph(kind: info.kind, highlighted: state.isEffectivelyMain(info))
            VStack(alignment: .leading, spacing: 2) {
                FlowLayout(spacing: 4, lineSpacing: 3) {
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(name == info.name ? name : "\(name) (\(info.name))")
                    ForEach(badges) { badge in
                        Badge(text: badge.text, tint: badge.tint)
                    }
                }
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            DisplayActionsMenu(info: info)
        }
    }

    private struct BadgeSpec: Identifiable {
        let text: String
        let tint: Color
        var id: String { text }
    }

    private var badges: [BadgeSpec] {
        var list: [BadgeSpec] = []
        // With HiDPI on, the helper screen holds the main role on the panel's behalf.
        if state.isEffectivelyMain(info) { list.append(BadgeSpec(text: "Main", tint: .accentColor)) }
        switch info.kind {
        case .builtIn: list.append(BadgeSpec(text: "Built-in", tint: .secondary))
        case .virtual: list.append(BadgeSpec(text: "Virtual", tint: .secondary))
        case .sidecar: list.append(BadgeSpec(text: "Sidecar", tint: .secondary))
        case .airPlay: list.append(BadgeSpec(text: "AirPlay", tint: .secondary))
        case .external, .unknown: break
        }
        if state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id) {
            list.append(BadgeSpec(text: "HiDPI", tint: .teal))
        }
        if info.isHDREnabled { list.append(BadgeSpec(text: "HDR", tint: .orange)) }
        if let master = DisplayRules.userMirrorMaster(of: info, state: state) {
            list.append(BadgeSpec(text: "Mirror of \(state.displayName(master))", tint: .secondary))
        }
        if state.blackedOut.contains(info.id) { list.append(BadgeSpec(text: "Blackout", tint: .secondary)) }
        if info.isAsleep { list.append(BadgeSpec(text: "Asleep", tint: .secondary)) }
        return list
    }

    private var caption: String {
        let target = state.modeTarget(for: info.id)
        if let mode = MenuDataCache.shared.currentMode(for: target) {
            return MenuFormat.modeSummary(mode)
        }
        if let transport = info.transport, !transport.isEmpty { return "\(info.kind.label) · \(transport)" }
        return info.kind.label
    }
}

/// Rounded tile with the display kind's symbol; accent-filled for the main display.
struct DisplayGlyph: View {
    let kind: DisplayKind
    var highlighted: Bool

    var body: some View {
        Image(systemName: kind.symbolName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(highlighted ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary.opacity(0.8)))
            .frame(width: 28, height: 28)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(highlighted ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.08)))
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Mirror status

struct MirrorStatusRow: View {
    let info: DisplayInfo
    let masterID: DisplayID

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        HStack(spacing: 8) {
            RowIcon(symbol: "rectangle.on.rectangle", tint: .accentColor)
            Text("Mirroring \(state.displayName(masterID))")
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button("Stop") {
                MenuActions.stopMirroring(info)
            }
            .buttonStyle(PillButtonStyle())
            .help("Stop mirroring and use \(state.displayName(info)) as a separate display")
        }
    }
}

// MARK: - Actions menu

/// The "…" button in a card's title row.
struct DisplayActionsMenu: View {
    let info: DisplayInfo
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        Menu {
            DisplayActionsMenuContent(info: info)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .regular))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions for \(state.displayName(info))")
        .accessibilityLabel("More actions for \(state.displayName(info))")
    }
}

/// Items shared by the "…" menu and the card's context menu.
struct DisplayActionsMenuContent: View {
    let info: DisplayInfo
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let others = state.visibleDisplays.filter { $0.id != info.id }
        let master = DisplayRules.userMirrorMaster(of: info, state: state)
        let hiDPIActive = state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id)
        let pipActive = DisplayRules.pipSession(for: info, state: state) != nil
        let blackedOut = state.blackedOut.contains(info.id)
        let blackoutBlockReason = DisplayRules.blackoutBlockReason(for: info, state: state)
        let disconnectBlockReason = state.disconnectBlockReason(for: info.id)
        let isOwnVirtualScreen = state.isOwnVirtualScreen(info.id)
        let presets = MenuDataCache.shared.presets(for: info)

        Button {
            MenuActions.setMainDisplay(info)
        } label: {
            Label("Set as Main Display", systemImage: "menubar.rectangle")
        }
        .disabled(state.isEffectivelyMain(info) || master != nil)

        mirrorMenu(others: others, master: master, hiDPIActive: hiDPIActive)

        if info.canRotate {
            Menu {
                ForEach([0, 90, 180, 270], id: \.self) { degrees in
                    Toggle(isOn: Binding(get: { info.rotation == degrees }, set: { _ in MenuActions.setRotation(degrees, for: info) })) {
                        Text(degrees == 0 ? "Standard (0°)" : "\(degrees)°")
                    }
                }
            } label: {
                Label("Rotation", systemImage: "rotate.right")
            }
        }

        if info.supportsHDR {
            Toggle(isOn: Binding(get: { info.isHDREnabled }, set: { MenuActions.setHDR($0, for: info) })) {
                Label("High Dynamic Range", systemImage: MenuSymbol.hdr)
            }
        }

        if !presets.isEmpty {
            presetMenu(presets)
        }

        Divider()

        Button {
            MenuActions.togglePIP(info)
        } label: {
            Label(pipActive ? "Stop Picture in Picture" : "Picture in Picture", systemImage: pipActive ? "pip.exit" : "pip.enter")
        }
        .disabled(Services.stream == nil)

        streamMenu(others: others)

        Toggle(isOn: Binding(get: { blackedOut }, set: { MenuActions.setBlackout($0, for: info) })) {
            Label("Blackout", systemImage: "moon.fill")
        }
        .disabled(blackoutBlockReason != nil)
        .help(blackoutBlockReason ?? DisplayRules.blackoutHelp(isActive: blackedOut))

        Divider()

        Button {
            MenuActions.disconnect(info)
        } label: {
            Label(isOwnVirtualScreen ? "Disconnect Virtual Screen" : "Disconnect", systemImage: "eject")
        }
        .disabled(disconnectBlockReason != nil)
        .help(disconnectBlockReason ?? (isOwnVirtualScreen
            ? "Disconnect this virtual screen (connect it again under Virtual Screens)"
            : "Turn this display off in software (reconnect it under Disconnected)"))

        Button {
            MenuActions.setHiddenInMenu(true, key: info.key)
        } label: {
            Label("Hide from Menu", systemImage: "eye.slash")
        }

        Divider()

        Button {
            MenuActions.openSettings(tab: .displays, display: info.key)
        } label: {
            Label("Display Settings…", systemImage: "gearshape")
        }
    }

    @ViewBuilder
    private func mirrorMenu(others: [DisplayInfo], master: DisplayID?, hiDPIActive: Bool) -> some View {
        let targets = others.filter { DisplayRules.userMirrorMaster(of: $0, state: state) == nil }
        let anyMirroring = state.displays.contains { DisplayRules.userMirrorMaster(of: $0, state: state) != nil }
        Menu {
            if hiDPIActive {
                Text("Turn off HiDPI to mirror this display")
            } else {
                ForEach(targets) { other in
                    Toggle(isOn: Binding(get: { master == other.id }, set: { _ in
                        guard master != other.id else { return }
                        MenuActions.mirror(info, of: other)
                    })) {
                        Text(state.displayName(other))
                    }
                }
                if master != nil || anyMirroring {
                    Divider()
                }
                if master != nil {
                    Button("Stop Mirroring") { MenuActions.stopMirroring(info) }
                }
                if anyMirroring {
                    Button("Stop All Mirroring") { MenuActions.stopAllMirroring() }
                }
            }
        } label: {
            Label("Mirror", systemImage: "rectangle.on.rectangle")
        }
        .disabled(!hiDPIActive && targets.isEmpty && master == nil && !anyMirroring)
    }

    @ViewBuilder
    private func presetMenu(_ presets: [DisplayPresetInfo]) -> some View {
        let groups = Dictionary(grouping: presets, by: \.group).sorted { $0.key < $1.key }
        Menu {
            ForEach(Array(groups.enumerated()), id: \.element.key) { index, group in
                if index > 0 { Divider() }
                ForEach(group.value) { preset in
                    Toggle(isOn: Binding(get: { preset.isActive }, set: { _ in
                        guard !preset.isActive else { return }
                        MenuActions.activatePreset(preset, for: info)
                    })) {
                        Text(preset.name)
                    }
                    .disabled(!preset.isValid)
                    .help(preset.detail ?? preset.name)
                }
            }
        } label: {
            Label("Reference Preset", systemImage: "slider.horizontal.3")
        }
    }

    @ViewBuilder
    private func streamMenu(others: [DisplayInfo]) -> some View {
        let sessions = DisplayRules.streams(of: info, state: state)
        Menu {
            ForEach(others) { target in
                let session = sessions.first { DisplayRules.session($0, covers: target, state: state) }
                Toggle(isOn: Binding(get: { session != nil }, set: { _ in
                    if let session {
                        MenuActions.stopSession(session.id)
                    } else {
                        MenuActions.startStream(source: info, target: target)
                    }
                })) {
                    Text(state.displayName(target))
                }
            }
            if !sessions.isEmpty {
                Divider()
                Button("Stop Streaming") {
                    sessions.forEach { MenuActions.stopSession($0.id) }
                }
            }
        } label: {
            Label("Stream to", systemImage: MenuSymbol.stream)
        }
        .disabled(Services.stream == nil || (others.isEmpty && sessions.isEmpty))
    }
}

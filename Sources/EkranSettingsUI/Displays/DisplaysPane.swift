import SwiftUI
import EkranCore

/// Sub-sections of the Displays pane.
enum DisplaySubTab: String, CaseIterable, Identifiable {
    case overview, resolution, color, ddc, edid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .resolution: return "Resolution"
        case .color: return "Brightness & Color"
        case .ddc: return "DDC"
        case .edid: return "EDID"
        }
    }
}

/// Displays: a display picker strip (online + soft-disconnected displays) and per-display sub-tabs.
struct DisplaysPane: View {
    @ObservedObject private var state = AppState.shared
    @AppStorage("EkranSettings.displaySubTab") private var subTab: DisplaySubTab = .overview
    @State private var refreshTick = 0

    var body: some View {
        VStack(spacing: 0) {
            DisplayStrip(selectedKey: selectedKey, onSelect: select)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 10)
            Picker("Section", selection: $subTab) {
                ForEach(DisplaySubTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 580)
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
            .disabled(selectedInfo == nil)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear(perform: ensureSelection)
        .onChange(of: state.displays) { ensureSelection() }
        .onChange(of: state.disconnectedDisplays) { ensureSelection() }
        .onReceive(AppEvents.shared.displaysChanged) { _ in refreshTick &+= 1 }
    }

    @ViewBuilder private var content: some View {
        if let info = selectedInfo {
            Group {
                switch subTab {
                case .overview: DisplayOverviewTab(info: info, refreshTick: refreshTick)
                case .resolution: DisplayResolutionTab(info: info, refreshTick: refreshTick)
                case .color: DisplayColorTab(info: info, refreshTick: refreshTick)
                case .ddc: DisplayDDCTab(info: info, refreshTick: refreshTick)
                case .edid: DisplayEDIDTab(info: info, refreshTick: refreshTick)
                }
            }
            .id(info.key)
        } else if let disconnected = selectedDisconnected {
            ContentUnavailableView {
                Label(disconnected.name, systemImage: "display.trianglebadge.exclamationmark")
            } description: {
                Text("This display was disconnected by Ekran. Reconnect it to change its settings.")
            } actions: {
                Button("Reconnect") { DisplayActions.reconnect(disconnected) }
            }
        } else {
            ContentUnavailableView("No Displays", systemImage: "display",
                                   description: Text("Ekran has not detected any display yet."))
        }
    }

    // MARK: Selection

    private var selectedKey: DisplayKey? {
        state.settingsDisplay ?? state.mainVisibleDisplay?.key
    }

    private var selectedInfo: DisplayInfo? {
        guard let key = selectedKey else { return nil }
        if let info = state.visibleDisplays.first(where: { $0.key == key }) { return info }
        if state.disconnectedDisplays.contains(where: { $0.key == key }) { return nil }
        return state.mainVisibleDisplay
    }

    private var selectedDisconnected: DisconnectedDisplay? {
        guard let key = selectedKey else { return nil }
        return state.disconnectedDisplays.first { $0.key == key }
    }

    private func select(_ key: DisplayKey) {
        guard state.settingsDisplay != key else { return }
        state.settingsDisplay = key
    }

    /// Defaults the selection to the main display when nothing (or a vanished display) is selected.
    private func ensureSelection() {
        if let key = state.settingsDisplay,
           state.visibleDisplays.contains(where: { $0.key == key }) || state.disconnectedDisplays.contains(where: { $0.key == key }) {
            return
        }
        if let main = state.mainVisibleDisplay, state.settingsDisplay != main.key {
            state.settingsDisplay = main.key
        }
    }
}

/// Shared display commands used by several panes.
enum DisplayActions {
    static func reconnect(_ display: DisconnectedDisplay) {
        UIAction.run("Reconnect \(display.name)") {
            try Services.display?.reconnect(display.id)
        }
        SettingsLog.info("Reconnect requested for \(display.name)")
    }
}

/// Horizontal list of display tiles used to pick the display being configured.
private struct DisplayStrip: View {
    @ObservedObject private var state = AppState.shared
    let selectedKey: DisplayKey?
    let onSelect: (DisplayKey) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(state.visibleDisplays) { info in
                    DisplayStripTile(title: state.displayName(info), subtitle: state.modeSummary(of: info),
                                     symbol: info.kind.symbolName, badges: badges(for: info),
                                     isSelected: info.key == selectedKey, isDisconnected: false,
                                     action: { onSelect(info.key) })
                }
                ForEach(state.disconnectedDisplays) { display in
                    DisplayStripTile(title: SettingsStore.shared.displaySettings(for: display.key).alias ?? display.name,
                                     subtitle: "Disconnected", symbol: "display", badges: [],
                                     isSelected: display.key == selectedKey, isDisconnected: true,
                                     action: { onSelect(display.key) },
                                     reconnect: { DisplayActions.reconnect(display) })
                }
            }
            .padding(2)
        }
    }

    private func badges(for info: DisplayInfo) -> [(String, Color)] {
        var result: [(String, Color)] = []
        if state.isEffectivelyMain(info) { result.append(("Main", .accentColor)) }
        if state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id) {
            result.append(("HiDPI", .purple))
        }
        if state.userMirrorMaster(of: info) != nil { result.append(("Mirror", .orange)) }
        if state.blackedOut.contains(info.id) { result.append(("Off", .secondary)) }
        if info.isAsleep { result.append(("Asleep", .secondary)) }
        return result
    }
}

private struct DisplayStripTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    let badges: [(String, Color)]
    let isSelected: Bool
    let isDisconnected: Bool
    let action: () -> Void
    var reconnect: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    ForEach(badges, id: \.0) { badge in
                        StatusBadge(badge.0, color: badge.1)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let reconnect {
                Button("Reconnect", action: reconnect)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minWidth: 170, alignment: .leading)
        .opacity(isDisconnected ? 0.6 : 1)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture(perform: action)
        .accessibilityElement(children: reconnect == nil ? .combine : .contain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}

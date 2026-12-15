import SwiftUI
import EkranCore

/// Displays › Resolution: mode table, HiDPI mirroring, rotation, mirroring, HDR, reference presets, underscan.
struct DisplayResolutionTab: View {
    let info: DisplayInfo
    let refreshTick: Int

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared

    @State private var modes: [DisplayMode] = []
    @State private var currentMode: DisplayMode?
    @State private var nativeSize: ResolutionSize?
    @State private var presets: [DisplayPresetInfo] = []
    @State private var underscanRange: ClosedRange<Int>?
    @State private var underscanValue: Int?
    @State private var selection: DisplayMode.ID?
    @State private var sortOrder: [KeyPathComparator<ModeRow>] = []
    @State private var hiDPIOnly = false
    @State private var search = ""
    @State private var pendingLookAlike: ResolutionSize?

    /// Display whose modes are listed/changed (the HiDPI helper while HiDPI mirroring is active).
    private var target: DisplayID { state.modeTarget(for: info.id) }
    private var general: GeneralSettings { store.settings.general }
    private var hiDPIActive: Bool { state.hiDPIMirrors[info.id] != nil }
    private var hiDPISetupPending: Bool { state.pendingHiDPISetups.contains(info.id) }

    var body: some View {
        Form {
            pendingSection
            modesSection
            hiDPISection
            orientationSection
            hdrSection
            underscanSection
        }
        .formStyle(.grouped)
        .task(id: LoadKey(display: info.id, target: target, hidden: general.showHiddenModes, tick: refreshTick)) {
            reload()
        }
        .onChange(of: pendingChange?.change) { _, change in
            // Newly applied, kept or reverted (here, in the display service's own panel or by its timeout).
            reload()
            if change == nil { selection = currentMode?.id }
        }
    }

    // MARK: Loading

    private struct LoadKey: Hashable {
        let display: DisplayID
        let target: DisplayID
        let hidden: Bool
        let tick: Int
    }

    private func reload() {
        guard let service = Services.display else { return }
        modes = service.modes(for: target, includeHidden: general.showHiddenModes)
        currentMode = service.currentMode(for: target) ?? state.display(target)?.currentMode
        let physicalModes = target == info.id ? modes : service.modes(for: info.id, includeHidden: false)
        nativeSize = ResolutionCatalog.nativeResolution(modes: physicalModes, info: info)
        presets = service.presets(for: info.id)
        underscanRange = service.underscanRange(for: info.id)
        underscanValue = service.underscan(for: info.id)
        if selection == nil || !modes.contains(where: { $0.id == selection }) {
            selection = currentMode?.id
        }
        if pendingLookAlike == nil, let config = store.displaySettings(for: info.key).hiDPIMirror,
           let width = config.width, let height = config.height {
            pendingLookAlike = ResolutionSize(width: width, height: height)
        }
    }

    // MARK: Pending (unconfirmed) mode change

    /// The tentatively applied risky mode of this display, keyed by the ID the display service uses for it
    /// (the mode target — the HiDPI helper while HiDPI is active — or the display itself).
    private var pendingChange: (id: DisplayID, change: PendingModeChange)? {
        for id in [target, info.id] {
            if let change = state.pendingModeChanges[id] { return (id, change) }
        }
        return nil
    }

    @ViewBuilder private var pendingSection: some View {
        if let pending = pendingChange {
            Section {
                PendingModeRow(change: pending.change,
                               onKeep: { keepPendingMode(pending.id) },
                               onRevert: { revertPendingMode(pending.id) })
            }
        }
    }

    private func keepPendingMode(_ id: DisplayID) {
        guard let service = Services.display else {
            UIAction.fail("Keep resolution", "The display service is not available.")
            return
        }
        service.confirmPendingMode(for: id)
        SettingsLog.info("Kept the new mode of \(state.displayName(info))")
    }

    private func revertPendingMode(_ id: DisplayID) {
        guard let service = Services.display else {
            UIAction.fail("Restore previous resolution", "The display service is not available.")
            return
        }
        service.revertPendingMode(for: id)
        SettingsLog.info("Reverted the new mode of \(state.displayName(info))")
        reload()
        selection = currentMode?.id
    }

    // MARK: Modes

    private var modesSection: some View {
        Section {
            filterBar
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn(Text(Image(systemName: "star")), value: \ModeRow.favoriteRank) { row in
                    Button {
                        toggleFavorite(row.mode)
                    } label: {
                        Image(systemName: row.isFavorite ? "star.fill" : "star")
                            .foregroundStyle(row.isFavorite ? Color.yellow : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(row.isFavorite ? "Remove from favorites" : "Add to favorites")
                }
                .width(26)
                TableColumn("Resolution", value: \ModeRow.area) { row in
                    HStack(spacing: 4) {
                        Text(row.mode.resolutionLabel)
                            .fontWeight(row.isCurrent ? .semibold : .regular)
                        if row.isCurrent {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                                .help("Current mode")
                        }
                    }
                }
                .width(min: 110, ideal: 132)
                TableColumn("Scale", value: \ModeRow.scale) { row in
                    Text(row.mode.isHiDPI ? "HiDPI" : "1×")
                        .foregroundStyle(row.mode.isHiDPI ? Color.primary : Color.secondary)
                }
                .width(min: 44, ideal: 54)
                TableColumn("Refresh", value: \ModeRow.refresh) { row in
                    Text(row.mode.refreshLabel).monospacedDigit()
                }
                .width(min: 58, ideal: 70)
                TableColumn("Pixels", value: \ModeRow.pixelArea) { row in
                    Text(Format.resolution(row.mode.pixelWidth, row.mode.pixelHeight))
                        .foregroundStyle(.secondary)
                }
                .width(min: 90, ideal: 110)
                TableColumn("Aspect", value: \ModeRow.aspect) { row in
                    Text(row.mode.aspectRatioLabel)
                }
                .width(min: 44, ideal: 54)
                TableColumn("Flags") { row in
                    ModeFlags(mode: row.mode)
                }
            }
            .frame(height: 270)
            .contextMenu(forSelectionType: DisplayMode.ID.self) { ids in
                if let id = ids.first, let mode = mode(withID: id) {
                    Button("Apply \(mode.resolutionLabel) @ \(mode.refreshLabel)") { apply(mode) }
                        .disabled(isCurrent(mode))
                    Button(isFavorite(mode) ? "Remove from Favorites" : "Add to Favorites") { toggleFavorite(mode) }
                    Divider()
                    Button("Copy Resolution") { Pasteboard.copy("\(mode.width)x\(mode.height)\(mode.isHiDPI ? "h" : "")") }
                }
            } primaryAction: { ids in
                if let id = ids.first, let mode = mode(withID: id) { apply(mode) }
            }
            HStack {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply") {
                    if let mode = selectedMode { apply(mode) }
                }
                .disabled(selectedMode.map(isCurrent) ?? true)
            }
        } header: {
            Text(hiDPIActive ? "Resolution (HiDPI)" : "Resolution")
        } footer: {
            SectionFooter(modesFooter)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Toggle("HiDPI only", isOn: $hiDPIOnly)
                .toggleStyle(.checkbox)
            Toggle("Hidden modes", isOn: $store.settings.general.showHiddenModes)
                .toggleStyle(.checkbox)
                .help("Include modes macOS does not offer (applied through private APIs)")
            Menu {
                Toggle("Low-resolution duplicates", isOn: $store.settings.general.showLowResolutionModes)
                Toggle("Unsafe modes", isOn: $store.settings.general.hideUnsafeModes.inverted)
            } label: {
                Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $search, prompt: Text("Search modes"))
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            .frame(width: 180)
        }
    }

    private var filteredModes: [DisplayMode] {
        var list = modes
        if general.hideUnsafeModes {
            list = list.filter { $0.isUsableForDesktopGUI || isCurrent($0) }
        }
        if !general.showLowResolutionModes {
            let hiDPISizes = Set(list.filter(\.isHiDPI).map { "\($0.width)x\($0.height)" })
            list = list.filter { $0.isHiDPI || !hiDPISizes.contains("\($0.width)x\($0.height)") || isCurrent($0) }
        }
        if hiDPIOnly {
            list = list.filter(\.isHiDPI)
        }
        let tokens = search.lowercased().split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        if !tokens.isEmpty {
            list = list.filter { mode in
                let haystack = searchText(for: mode)
                return tokens.allSatisfy { haystack.contains($0) }
            }
        }
        return list
    }

    private func searchText(for mode: DisplayMode) -> String {
        var parts = ["\(mode.width)x\(mode.height)", "\(mode.width)×\(mode.height)", "\(mode.pixelWidth)x\(mode.pixelHeight)",
                     mode.refreshLabel.lowercased(), "\(Int(mode.refreshRate.rounded()))hz", mode.aspectRatioLabel,
                     mode.isHiDPI ? "hidpi retina 2x" : "1x lodpi"]
        if mode.isNative { parts.append("native") }
        if mode.isDefault { parts.append("default") }
        if mode.isHidden { parts.append("hidden") }
        if mode.isVRR { parts.append("vrr adaptive") }
        if mode.isProMotion { parts.append("promotion") }
        if mode.isBelowNotch { parts.append("below notch") }
        if !mode.isUsableForDesktopGUI { parts.append("unsafe") }
        return parts.joined(separator: " ")
    }

    private var rows: [ModeRow] {
        let favorites = Set(store.displaySettings(for: info.key).favoriteResolutions)
        let list = filteredModes.map { ModeRow(mode: $0, isCurrent: isCurrent($0), isFavorite: favorites.contains($0.resolutionKey)) }
        return sortOrder.isEmpty ? list : list.sorted(using: sortOrder)
    }

    private var summary: String {
        let count = filteredModes.count
        var text = count == 1 ? "1 mode" : "\(count) modes"
        if count != modes.count { text += " of \(modes.count)" }
        if let currentMode {
            text += " · Current: \(currentMode.resolutionLabel)\(currentMode.isHiDPI ? " HiDPI" : "") @ \(currentMode.refreshLabel)"
        }
        return text
    }

    private var modesFooter: String {
        var text = "Double-click a mode or select it and click Apply. Stars mark favorites, which the Ekran menu lists first."
        if hiDPIActive {
            text += " HiDPI is active, so these are the modes of the HiDPI helper screen this display mirrors."
        }
        text += " Hidden and unsafe modes are only tried at first — whether you pick them here, in the menu, with a shortcut or from the command line: Ekran asks “Keep this resolution?” and switches back after \(Int(ModeConfirmation.timeout)) seconds unless you keep the new mode."
        return text
    }

    private var selectedMode: DisplayMode? {
        selection.flatMap(mode(withID:))
    }

    private func mode(withID id: DisplayMode.ID) -> DisplayMode? {
        modes.first { $0.id == id }
    }

    private func isCurrent(_ mode: DisplayMode) -> Bool {
        guard let current = currentMode else { return false }
        if mode.id == current.id { return true }
        return mode.modeID == current.modeID && mode.width == current.width && mode.height == current.height
            && mode.isHiDPI == current.isHiDPI
    }

    private func isFavorite(_ mode: DisplayMode) -> Bool {
        store.displaySettings(for: info.key).favoriteResolutions.contains(mode.resolutionKey)
    }

    private func toggleFavorite(_ mode: DisplayMode) {
        store.updateDisplay(info.key) { settings in
            if let index = settings.favoriteResolutions.firstIndex(of: mode.resolutionKey) {
                settings.favoriteResolutions.remove(at: index)
            } else {
                settings.favoriteResolutions.append(mode.resolutionKey)
            }
        }
    }

    /// Applies a mode through the display service. Risky (hidden or unsafe) modes are applied tentatively by the
    /// service, which owns the "Keep this resolution?" countdown and the automatic revert (see `pendingSection`).
    private func apply(_ mode: DisplayMode) {
        guard !isCurrent(mode) else { return }
        let target = self.target
        let applied = UIAction.value("Change resolution") { () -> Bool in
            guard let service = Services.display else { throw EkranError("The display service is not available.") }
            try service.setMode(mode, for: target)
            return true
        } ?? false
        guard applied else { return }
        SettingsLog.info("Applied \(mode.resolutionLabel)\(mode.isHiDPI ? " HiDPI" : "") @ \(mode.refreshLabel) on \(state.displayName(info))")
        currentMode = mode
        selection = mode.id
    }

    // MARK: HiDPI mirroring

    private var showsHiDPISection: Bool {
        info.kind == .external || info.kind == .unknown
    }

    private var hiDPISupported: Bool {
        Services.virtualScreens?.isSupported ?? false
    }

    @ViewBuilder private var hiDPISection: some View {
        if showsHiDPISection {
            Section {
                Toggle(isOn: hiDPIEnabledBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("HiDPI (Retina) rendering")
                        Text(hiDPISetupPending
                             ? "Enabling HiDPI…"
                             : (hiDPIActive ? "Active — rendering at 2× through a hidden virtual screen" : "Off"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!hiDPISupported)
                Picker("Looks like", selection: lookAlikeBinding) {
                    Text(nativeLabel).tag(ResolutionSize?.none)
                    ForEach(lookAlikeOptions) { size in
                        Text(size.label).tag(Optional(size))
                    }
                }
                .disabled(!hiDPISupported || hiDPISetupPending)
            } header: {
                Text("HiDPI")
            } footer: {
                SectionFooter(hiDPISupported
                    ? "Makes text and UI razor-sharp on displays without native HiDPI modes: Ekran creates a hidden virtual screen with 2× modes, mirrors this display to it and lets macOS scale the picture down. “Looks like” sets the apparent size of the desktop. Uses some extra GPU power; refresh rate follows the helper screen."
                    : "HiDPI mirroring needs virtual screen support (CGVirtualDisplay), which is not available on this system.")
            }
        }
    }

    private var nativeLabel: String {
        guard let nativeSize else { return "Native resolution" }
        return "Native (\(nativeSize.label))"
    }

    private var lookAlikeOptions: [ResolutionSize] {
        var options = nativeSize.map { ResolutionCatalog.lookAlike(native: $0, includeNative: false) } ?? []
        if let selected = selectedLookAlike, !options.contains(selected) {
            options.append(selected)
            options.sort { $0.width * $0.height > $1.width * $1.height }
        }
        return options
    }

    private var selectedLookAlike: ResolutionSize? {
        if hiDPIActive, !hiDPISetupPending, let config = store.displaySettings(for: info.key).hiDPIMirror {
            if let width = config.width, let height = config.height { return ResolutionSize(width: width, height: height) }
            return nil
        }
        return pendingLookAlike
    }

    private var hiDPIEnabledBinding: Binding<Bool> {
        Binding(
            get: { hiDPIActive || hiDPISetupPending },
            set: { enabled in
                if enabled {
                    enableHiDPI(pendingLookAlike)
                } else {
                    Services.virtualScreens?.disableHiDPIMirror(for: info.id)
                    SettingsLog.info("Disabled HiDPI on \(state.displayName(info))")
                }
            }
        )
    }

    private var lookAlikeBinding: Binding<ResolutionSize?> {
        Binding(
            get: { selectedLookAlike },
            set: { size in
                pendingLookAlike = size
                if hiDPIActive && !hiDPISetupPending { changeLookAlike(size) }
            }
        )
    }

    /// HiDPI is already active: save the new size (enableHiDPIMirror would refuse, HiDPI being enabled). The virtual
    /// screen service observes the setting and switches the helper to that size, or rebuilds it without such a mode.
    /// Never sets `enabled = true` on its own, so a setup in progress or a failed setup cannot be turned on silently.
    private func changeLookAlike(_ size: ResolutionSize?) {
        guard store.displaySettings(for: info.key).hiDPIMirror?.enabled == true else { return }
        store.updateDisplay(info.key) { settings in
            guard var config = settings.hiDPIMirror, config.enabled else { return }
            config.width = size?.width
            config.height = size?.height
            settings.hiDPIMirror = config
        }
        SettingsLog.info("HiDPI on \(state.displayName(info)) now looks like \(size?.label ?? "native")")
    }

    private func enableHiDPI(_ size: ResolutionSize?) {
        let existing = store.displaySettings(for: info.key).hiDPIMirror
        let config = HiDPIMirrorConfig(enabled: true, width: size?.width, height: size?.height,
                                       helperVirtualScreenID: existing?.helperVirtualScreenID)
        let name = state.displayName(info)
        UIAction.run("Enable HiDPI on \(name)") {
            guard let service = Services.virtualScreens else { throw EkranError("Virtual screens are not available.") }
            try service.enableHiDPIMirror(for: info.id, config: config)
        }
        SettingsLog.info("HiDPI on \(name), looks like \(size?.label ?? "native")")
    }

    // MARK: Rotation & mirroring

    private var orientationSection: some View {
        Section {
            if info.canRotate {
                Picker("Rotation", selection: rotationBinding) {
                    Text("Standard").tag(0)
                    Text("90°").tag(90)
                    Text("180°").tag(180)
                    Text("270°").tag(270)
                }
            }
            Picker("Mirror", selection: mirrorBinding) {
                Text("Off").tag(DisplayID?.none)
                ForEach(mirrorCandidates) { display in
                    Text(state.displayName(display)).tag(Optional(display.id))
                }
            }
            .disabled(hiDPIActive || hiDPISetupPending || mirrorCandidates.isEmpty)
            let mirroredBy = state.mirrors(of: info.id)
            if !mirroredBy.isEmpty {
                LabeledContent("Mirrored by", value: mirroredBy.map { state.displayName($0) }.joined(separator: ", "))
            }
            if state.visibleDisplays.contains(where: { state.userMirrorMaster(of: $0) != nil }) {
                Button("Stop All Mirroring") {
                    UIAction.run("Stop mirroring") { try Services.display?.stopAllMirroring() }
                    SettingsLog.info("Stopped all mirroring")
                }
            }
        } header: {
            Text(info.canRotate ? "Rotation & Mirroring" : "Mirroring")
        } footer: {
            SectionFooter(hiDPIActive || hiDPISetupPending
                ? "Mirroring is managed by HiDPI rendering while it is active. Turn HiDPI off to mirror this display to another one."
                : "A mirrored display shows the same picture as the display it mirrors.")
        }
    }

    private var rotationBinding: Binding<Int> {
        Binding(
            get: { info.rotation },
            set: { degrees in
                guard degrees != info.rotation else { return }
                UIAction.run("Rotate display") { try Services.display?.setRotation(degrees, for: info.id) }
                SettingsLog.info("Rotation \(degrees)° on \(state.displayName(info))")
            }
        )
    }

    private var mirrorCandidates: [DisplayInfo] {
        var candidates = state.visibleDisplays.filter { $0.id != info.id && state.userMirrorMaster(of: $0) == nil }
        if let master = state.userMirrorMaster(of: info), !candidates.contains(where: { $0.id == master }),
           let display = state.display(master) {
            candidates.append(display)
        }
        return candidates
    }

    private var mirrorBinding: Binding<DisplayID?> {
        Binding(
            get: { state.userMirrorMaster(of: info) },
            set: { master in
                guard master != state.userMirrorMaster(of: info) else { return }
                let actualMaster = master.map { state.arrangementTarget(for: $0) }
                UIAction.run(master == nil ? "Stop mirroring" : "Mirror display") {
                    try Services.display?.mirror(info.id, of: actualMaster)
                }
                SettingsLog.info("Mirror \(state.displayName(info)) → \(master.map { state.displayName($0) } ?? "off")")
            }
        )
    }

    // MARK: HDR & presets

    @ViewBuilder private var hdrSection: some View {
        if info.supportsHDR || !presets.isEmpty {
            Section {
                if info.supportsHDR {
                    Toggle("High Dynamic Range", isOn: Binding(
                        get: { info.isHDREnabled },
                        set: { enabled in
                            UIAction.run(enabled ? "Enable HDR" : "Disable HDR") { try Services.display?.setHDR(enabled, for: info.id) }
                            SettingsLog.info("HDR \(enabled ? "on" : "off") on \(state.displayName(info))")
                        }
                    ))
                }
                if !presets.isEmpty {
                    Picker("Reference preset", selection: presetBinding) {
                        if activePreset == nil {
                            Text("Custom").tag(Int?.none)
                        }
                        ForEach(Array(presetGroups.enumerated()), id: \.offset) { index, group in
                            if index > 0 { Divider() }
                            ForEach(group) { preset in
                                Text(preset.name).tag(Optional(preset.id))
                            }
                        }
                    }
                    if let detail = activePreset?.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("HDR & Reference Presets")
            } footer: {
                SectionFooter("HDR lets HDR video and games use the display's full brightness range. Reference presets (XDR and Apple displays) lock color gamut, white point and brightness for color-critical work.")
            }
        }
    }

    private var activePreset: DisplayPresetInfo? {
        presets.first(where: \.isActive)
    }

    private var presetGroups: [[DisplayPresetInfo]] {
        Dictionary(grouping: presets.filter(\.isValid), by: \.group)
            .sorted { $0.key < $1.key }
            .map(\.value)
    }

    private var presetBinding: Binding<Int?> {
        Binding(
            get: { activePreset?.id },
            set: { id in
                guard let id, id != activePreset?.id else { return }
                UIAction.run("Activate reference preset") { try Services.display?.activatePreset(id, for: info.id) }
                presets = Services.display?.presets(for: info.id) ?? presets
                SettingsLog.info("Activated preset \(id) on \(state.displayName(info))")
            }
        )
    }

    // MARK: Underscan

    @ViewBuilder private var underscanSection: some View {
        if let range = underscanRange, range.upperBound > range.lowerBound {
            Section {
                SliderRow(title: "Underscan", value: Double(underscanValue ?? range.lowerBound),
                          range: Double(range.lowerBound)...Double(range.upperBound), step: 1,
                          format: { String(Int($0.rounded())) },
                          onCommit: { value in setUnderscan(Int(value.rounded())) })
            } header: {
                Text("Underscan")
            } footer: {
                SectionFooter("Shrinks the picture so TVs and projectors that crop the edges (overscan) show the whole desktop. The screen may flash briefly when the value is applied.")
            }
        }
    }

    private func setUnderscan(_ value: Int) {
        guard value != underscanValue else { return }
        UIAction.run("Set underscan") { try Services.display?.setUnderscan(value, for: info.id) }
        underscanValue = Services.display?.underscan(for: info.id) ?? value
        SettingsLog.info("Underscan \(value) on \(state.displayName(info))")
    }
}

// MARK: - Table rows

struct ModeRow: Identifiable {
    let mode: DisplayMode
    let isCurrent: Bool
    let isFavorite: Bool

    var id: DisplayMode.ID { mode.id }
    var area: Int { mode.width * mode.height }
    var pixelArea: Int { mode.pixelWidth * mode.pixelHeight }
    var scale: Double { mode.scale }
    var refresh: Double { mode.refreshRate }
    var aspect: Double { mode.aspectRatio }
    var favoriteRank: Int { isFavorite ? 0 : 1 }
}

/// Native / Default / Hidden / Below notch / VRR / ProMotion / Unsafe badges.
private struct ModeFlags: View {
    let mode: DisplayMode

    var body: some View {
        HStack(spacing: 3) {
            if mode.isNative { StatusBadge("Native", color: .green) }
            if mode.isDefault { StatusBadge("Default", color: .blue) }
            if mode.isHidden { StatusBadge("Hidden", color: .orange) }
            if mode.isBelowNotch {
                StatusBadge("Below notch", color: .teal)
                    .help("Leaves out the notch area: the menu bar sits below the camera housing")
            }
            if mode.isVRR { StatusBadge("VRR", color: .purple) }
            if mode.isProMotion { StatusBadge("ProMotion", color: .purple) }
            if !mode.isUsableForDesktopGUI { StatusBadge("Unsafe", color: .red) }
        }
    }
}

// MARK: - Pending mode confirmation

/// Inline "Keep this resolution?" prompt for a mode the display service applied tentatively. The service owns the
/// timer and reverts on its own when the deadline passes (also if this view is gone); this row only shows the
/// countdown and forwards Keep / Revert.
private struct PendingModeRow: View {
    let change: PendingModeChange
    let onKeep: () -> Void
    let onRevert: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("Keep this resolution?")
                    .font(.headline)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(message(at: context.date))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button("Revert", action: onRevert)
            Button("Keep", action: onKeep)
        }
        .padding(.vertical, 4)
    }

    private func message(at date: Date) -> String {
        let remaining = max(0, Int(change.deadline.timeIntervalSince(date).rounded(.up)))
        let previous = change.previous.map { "the previous mode (\($0.label))" } ?? "the previous mode"
        return "\(change.applied.label) is applied for now. Ekran switches back to \(previous) in \(remaining) s unless you keep it."
    }
}

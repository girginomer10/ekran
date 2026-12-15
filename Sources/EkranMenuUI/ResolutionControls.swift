import SwiftUI
import EkranCore

/// Resolution menu + refresh-rate menu + a "flexible scaling" slider (Larger Text ↔ More Space).
/// Modes are listed for — and applied to — the display's mode target (the HiDPI helper while HiDPI
/// mirroring is active).
struct ResolutionControls: View {
    let info: DisplayInfo
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }
    private var store: SettingsStore { .shared }
    @State private var sliderValue: Double = 0
    @State private var isDraggingSlider = false

    var body: some View {
        let target = state.modeTarget(for: info.id)
        let settings = store.displaySettings(for: info.key)
        let catalog = MenuDataCache.shared.catalog(for: target, general: store.settings.general,
                                                   favorites: settings.favoriteResolutions)
        let candidate = isDraggingSlider ? catalog.sliderEntry(at: sliderValue) : nil

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RowIcon(symbol: "aspectratio")
                ResolutionMenu(info: info, target: target, catalog: catalog, candidate: candidate)
                Spacer(minLength: 4)
                RefreshRateMenu(info: info, target: target, catalog: catalog)
            }
            if catalog.sliderEntries.count >= 2 {
                scalingSlider(catalog: catalog, target: target, candidate: candidate)
            }
        }
        .onChange(of: catalog.currentSliderIndex, initial: true) { _, index in
            if !isDraggingSlider { sliderValue = Double(index ?? 0) }
        }
    }

    @ViewBuilder
    private func scalingSlider(catalog: ResolutionCatalog, target: DisplayID, candidate: ResolutionEntry?) -> some View {
        let count = catalog.sliderEntries.count
        HStack(spacing: 8) {
            RowIcon(symbol: MenuSymbol.largerText)
                .help("Larger Text")
            MenuSlider(
                value: $sliderValue,
                range: 0...Double(count - 1),
                step: 1,
                trackHeight: 12,
                showsTicks: count <= 24,
                accessibilityLabel: "Scaling of \(state.displayName(info))",
                accessibilityValue: catalog.sliderEntry(at: sliderValue)?.mode.resolutionLabel,
                onEditingChanged: { editing in
                    isDraggingSlider = editing
                    guard !editing else { return }
                    applySlider(catalog: catalog, target: target)
                }
            )
            .help(candidate.map { "Release to switch to \($0.mode.resolutionLabel)" } ?? "Drag to change the scaling, release to apply")
            HStack {
                Spacer(minLength: 0)
                RowIcon(symbol: MenuSymbol.smallerText)
            }
            .frame(width: MenuMetrics.valueColumn)
            .help("More Space")
        }
    }

    /// Applies the resolution under the slider knob (on release).
    private func applySlider(catalog: ResolutionCatalog, target: DisplayID) {
        guard let entry = catalog.sliderEntry(at: sliderValue) else { return }
        let currentIndex = Double(catalog.currentSliderIndex ?? 0)
        if entry.key == catalog.currentKey {
            sliderValue = currentIndex
            return
        }
        if !MenuActions.setMode(entry.mode, target: target, for: info) {
            sliderValue = currentIndex
        }
    }
}

/// Pull-down listing resolutions in Favorites / HiDPI / Standard / Hidden sections.
struct ResolutionMenu: View {
    let info: DisplayInfo
    let target: DisplayID
    let catalog: ResolutionCatalog
    /// Resolution under the scaling slider while it is dragged (previewed in the label).
    let candidate: ResolutionEntry?

    var body: some View {
        Menu {
            section("Favorites", catalog.favorites, showsHiDPI: true)
            section("HiDPI", catalog.hiDPI, showsHiDPI: false)
            section("Standard", catalog.standard, showsHiDPI: false)
            section("Hidden", catalog.hidden, showsHiDPI: true)
            if let currentKey = catalog.currentKey, let current = catalog.current {
                Divider()
                Button {
                    MenuActions.toggleFavorite(currentKey, for: info.key)
                } label: {
                    if catalog.isCurrentFavorite {
                        Label("Remove \(current.resolutionLabel) from Favorites", systemImage: "star.slash")
                    } else {
                        Label("Add \(current.resolutionLabel) to Favorites", systemImage: "star")
                    }
                }
            }
        } label: {
            Text(labelText)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .disabled(catalog.entries.isEmpty)
        .help(candidate == nil ? "Resolution" : "Release the slider to apply")
        .accessibilityLabel("Resolution")
        .accessibilityValue(labelText)
    }

    private var labelText: String {
        if let candidate { return "→ " + candidate.mode.resolutionLabel + (candidate.mode.isHiDPI ? " HiDPI" : "") }
        guard let current = catalog.current else { return "Resolution" }
        return current.resolutionLabel + (current.isHiDPI ? " HiDPI" : "")
    }

    @ViewBuilder
    private func section(_ title: String, _ entries: [ResolutionEntry], showsHiDPI: Bool) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries) { entry in
                    Toggle(isOn: Binding(get: { entry.key == catalog.currentKey }, set: { _ in select(entry) })) {
                        Text(entry.menuTitle(showsHiDPI: showsHiDPI))
                    }
                }
            }
        }
    }

    private func select(_ entry: ResolutionEntry) {
        guard entry.key != catalog.currentKey else { return }
        MenuActions.setMode(entry.mode, target: target, for: info)
    }
}

/// Pull-down listing the refresh rates available for the current resolution.
struct RefreshRateMenu: View {
    let info: DisplayInfo
    let target: DisplayID
    let catalog: ResolutionCatalog

    var body: some View {
        let options = catalog.refreshOptions
        let knownRate = (catalog.current?.refreshRate ?? 0) > 0
        if !options.isEmpty && (options.count > 1 || knownRate) {
            HStack(spacing: 4) {
                Image(systemName: MenuSymbol.refreshRate)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Menu {
                    ForEach(options) { option in
                        Toggle(isOn: Binding(get: { option.id == catalog.currentRefreshID }, set: { _ in select(option) })) {
                            Text(option.label)
                        }
                    }
                } label: {
                    Text(catalog.currentRefreshID ?? "Refresh")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(options.count < 2)
            }
            .help(options.count < 2 ? "Only one refresh rate is available at this resolution" : "Refresh rate")
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Refresh rate")
        }
    }

    private func select(_ option: RefreshOption) {
        guard option.id != catalog.currentRefreshID else { return }
        MenuActions.setMode(option.mode, target: target, for: info)
    }
}

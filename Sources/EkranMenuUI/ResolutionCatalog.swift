import SwiftUI
import EkranCore

/// One resolution offered in the menu (all refresh-rate variants collapsed into a representative mode).
struct ResolutionEntry: Identifiable, Hashable {
    /// DisplayMode.resolutionKey, e.g. "1920x1080h".
    let key: String
    /// Mode applied when the entry is chosen: the current mode, else the variant at the current refresh
    /// rate, else the highest refresh rate.
    let mode: DisplayMode
    /// Every variant is only reachable through private APIs.
    let isHidden: Bool
    let isFavorite: Bool
    let isNative: Bool
    let isDefault: Bool
    /// On a notched built-in panel: the resolution leaves out the notch area (menu bar below the camera).
    let isBelowNotch: Bool
    /// The representative runs at a different refresh rate than the current mode.
    let refreshDiffers: Bool

    var id: String { key }
    var area: Int { mode.width * mode.height }

    /// Menu item title, e.g. "2560 × 1440 · Native", "1920 × 1080 HiDPI · 60 Hz" or "1728 × 1080 · No notch".
    func menuTitle(showsHiDPI: Bool) -> String {
        var parts = [mode.resolutionLabel + (showsHiDPI && mode.isHiDPI ? " HiDPI" : "")]
        if isNative {
            parts.append("Native")
        } else if isDefault {
            parts.append("Default")
        }
        if isBelowNotch { parts.append("No notch") }
        if refreshDiffers && mode.refreshRate > 0 { parts.append(mode.refreshLabel) }
        return parts.joined(separator: " · ")
    }
}

/// A refresh rate available for the current resolution.
struct RefreshOption: Identifiable, Hashable {
    let mode: DisplayMode
    let label: String
    var id: String { label }
}

/// Which modes the user wants to see (GeneralSettings subset).
struct ModeFilter: Hashable {
    var includeHidden: Bool
    var hideUnsafe: Bool
    var showLowResolution: Bool

    init(_ general: GeneralSettings) {
        includeHidden = general.showHiddenModes
        hideUnsafe = general.hideUnsafeModes
        showLowResolution = general.showLowResolutionModes
    }
}

/// Everything the resolution controls of one display need, derived from the service's mode list.
struct ResolutionCatalog {
    var current: DisplayMode?
    var currentKey: String?
    var entries: [ResolutionEntry] = []
    var favorites: [ResolutionEntry] = []
    var hiDPI: [ResolutionEntry] = []
    var standard: [ResolutionEntry] = []
    var hidden: [ResolutionEntry] = []
    var refreshOptions: [RefreshOption] = []
    var currentRefreshID: String?
    /// Resolutions with the same HiDPI-ness (and aspect ratio when possible) as the current mode,
    /// sorted from "Larger Text" (smallest) to "More Space" (largest).
    var sliderEntries: [ResolutionEntry] = []
    var currentSliderIndex: Int?

    static let empty = ResolutionCatalog()

    var isCurrentFavorite: Bool {
        guard let currentKey else { return false }
        return favorites.contains { $0.key == currentKey }
    }

    func sliderEntry(at value: Double) -> ResolutionEntry? {
        guard !sliderEntries.isEmpty else { return nil }
        let index = Int(value.rounded()).clamped(to: 0...(sliderEntries.count - 1))
        return sliderEntries[index]
    }

    /// Label of a refresh option ("120 Hz", "ProMotion", "144 Hz (VRR)").
    static func refreshTitle(_ mode: DisplayMode) -> String {
        if mode.isProMotion { return "ProMotion" }
        let base = mode.refreshRate > 0 ? mode.refreshLabel : "Default"
        return mode.isVRR ? "\(base) (VRR)" : base
    }

    // MARK: Building

    static func build(modes: [DisplayMode], current: DisplayMode?, filter: ModeFilter, favorites: [String]) -> ResolutionCatalog {
        func isCurrent(_ mode: DisplayMode) -> Bool {
            guard let current else { return false }
            return mode.modeID == current.modeID && mode.resolutionKey == current.resolutionKey
        }

        var usable = modes
        if filter.hideUnsafe {
            usable = usable.filter { $0.isUsableForDesktopGUI || isCurrent($0) }
        }
        if !filter.showLowResolution {
            // Non-HiDPI modes whose point size also exists as HiDPI are "low resolution" duplicates.
            let hiDPISizes = Set(usable.filter(\.isHiDPI).map { SizeKey(width: $0.width, height: $0.height) })
            usable = usable.filter { $0.isHiDPI || !hiDPISizes.contains(SizeKey(width: $0.width, height: $0.height)) || isCurrent($0) }
        }
        if let current, !usable.contains(where: isCurrent) {
            usable.append(current)
        }

        // Group variants by resolution, keeping first-seen order.
        var order: [String] = []
        var groups: [String: [DisplayMode]] = [:]
        for mode in usable {
            if groups[mode.resolutionKey] == nil { order.append(mode.resolutionKey) }
            groups[mode.resolutionKey, default: []].append(mode)
        }

        let favoriteSet = Set(favorites)
        var entries: [ResolutionEntry] = order.compactMap { key in
            guard let variants = groups[key], !variants.isEmpty else { return nil }
            let representative = pickRepresentative(variants, current: current)
            let refreshDiffers: Bool = {
                guard let current, current.refreshRate > 0, representative.refreshRate > 0 else { return false }
                return abs(representative.refreshRate - current.refreshRate) >= 0.6
            }()
            return ResolutionEntry(
                key: key,
                mode: representative,
                isHidden: variants.allSatisfy(\.isHidden),
                isFavorite: favoriteSet.contains(key),
                isNative: variants.contains(where: \.isNative),
                isDefault: variants.contains(where: \.isDefault),
                isBelowNotch: variants.contains(where: \.isBelowNotch),
                refreshDiffers: refreshDiffers
            )
        }
        entries.sort { a, b in
            if a.mode.width != b.mode.width { return a.mode.width > b.mode.width }
            if a.mode.height != b.mode.height { return a.mode.height > b.mode.height }
            return a.mode.isHiDPI && !b.mode.isHiDPI
        }

        var catalog = ResolutionCatalog()
        catalog.current = current
        catalog.currentKey = current?.resolutionKey
        catalog.entries = entries
        catalog.favorites = entries.filter(\.isFavorite)
        let rest = entries.filter { !$0.isFavorite }
        catalog.hiDPI = rest.filter { $0.mode.isHiDPI && !$0.isHidden }
        catalog.standard = rest.filter { !$0.mode.isHiDPI && !$0.isHidden }
        catalog.hidden = rest.filter(\.isHidden)

        if let current, let variants = groups[current.resolutionKey] {
            catalog.refreshOptions = refreshOptions(for: variants, current: current)
            catalog.currentRefreshID = refreshTitle(current)
        }

        catalog.sliderEntries = sliderEntries(from: entries, current: current)
        if let currentKey = catalog.currentKey, let index = catalog.sliderEntries.firstIndex(where: { $0.key == currentKey }) {
            catalog.currentSliderIndex = index
        } else if let current, !catalog.sliderEntries.isEmpty {
            let area = current.width * current.height
            catalog.currentSliderIndex = catalog.sliderEntries.indices.min {
                abs(catalog.sliderEntries[$0].area - area) < abs(catalog.sliderEntries[$1].area - area)
            }
        }
        return catalog
    }

    private struct SizeKey: Hashable {
        let width: Int
        let height: Int
    }

    /// Tie-breaker between variants: prefer visible modes, the current bit depth and VRR setting.
    private static func rank(_ mode: DisplayMode, current: DisplayMode?) -> Int {
        var score = 0
        if !mode.isHidden { score += 4 }
        if let current {
            if mode.bitDepth == current.bitDepth { score += 2 }
            if mode.isVRR == current.isVRR { score += 1 }
        }
        return score
    }

    private static func pickRepresentative(_ variants: [DisplayMode], current: DisplayMode?) -> DisplayMode {
        if let current, let same = variants.first(where: { $0.modeID == current.modeID }) {
            return same
        }
        if let current, current.refreshRate > 0 {
            let sameRate = variants.filter { $0.refreshRate > 0 && abs($0.refreshRate - current.refreshRate) < 0.6 }
            if let best = sameRate.max(by: { rank($0, current: current) < rank($1, current: current) }) {
                return best
            }
        }
        return variants.max { a, b in
            if abs(a.refreshRate - b.refreshRate) >= 0.01 { return a.refreshRate < b.refreshRate }
            return rank(a, current: current) < rank(b, current: current)
        } ?? variants[0]
    }

    private static func refreshOptions(for variants: [DisplayMode], current: DisplayMode) -> [RefreshOption] {
        var best: [String: DisplayMode] = [:]
        for mode in variants {
            let label = refreshTitle(mode)
            guard let existing = best[label] else {
                best[label] = mode
                continue
            }
            if existing.modeID == current.modeID { continue }
            if mode.modeID == current.modeID || rank(mode, current: current) > rank(existing, current: current) {
                best[label] = mode
            }
        }
        var options = best.map { RefreshOption(mode: $0.value, label: $0.key) }
        if options.count > 1 {
            // An unknown (0 Hz) rate next to real rates is just noise.
            options.removeAll { $0.mode.refreshRate <= 0 && $0.mode.modeID != current.modeID }
        }
        return options.sorted { a, b in
            if a.mode.isProMotion != b.mode.isProMotion { return a.mode.isProMotion }
            if abs(a.mode.refreshRate - b.mode.refreshRate) >= 0.01 { return a.mode.refreshRate > b.mode.refreshRate }
            return !a.mode.isVRR && b.mode.isVRR
        }
    }

    private static func sliderEntries(from entries: [ResolutionEntry], current: DisplayMode?) -> [ResolutionEntry] {
        guard !entries.isEmpty else { return [] }
        let wantsHiDPI = current?.isHiDPI ?? entries.contains(where: \.mode.isHiDPI)
        var candidates = entries.filter { $0.mode.isHiDPI == wantsHiDPI }
        if let current {
            let aspect = current.aspectRatioLabel
            let sameAspect = candidates.filter { $0.mode.aspectRatioLabel == aspect }
            if sameAspect.count >= 2 { candidates = sameAspect }
        }
        return candidates.sorted { a, b in
            if a.area != b.area { return a.area < b.area }
            return a.mode.width < b.mode.width
        }
    }
}

// MARK: - Cache

/// Memoizes service queries that are too expensive to run on every SwiftUI body evaluation
/// (AppState republishes many times per second while a brightness slider is dragged).
/// Entries are keyed by the display's published `DisplayInfo`, so any reconfiguration the display
/// service reports invalidates them; `invalidateAll()` (popover shown) forces fresh data.
/// Main thread only.
final class MenuDataCache {
    static let shared = MenuDataCache()

    private struct CatalogKey: Equatable {
        let info: DisplayInfo?
        let filter: ModeFilter
        let favorites: [String]
        let generation: Int
    }

    private var generation = 0
    private var catalogs: [DisplayID: (key: CatalogKey, catalog: ResolutionCatalog)] = [:]
    private var currentModes: [DisplayID: (info: DisplayInfo?, generation: Int, mode: DisplayMode?)] = [:]
    private var presets: [DisplayID: (info: DisplayInfo, generation: Int, presets: [DisplayPresetInfo])] = [:]

    private init() {}

    func invalidateAll() {
        generation &+= 1
        catalogs.removeAll()
        currentModes.removeAll()
        presets.removeAll()
    }

    func invalidate(_ id: DisplayID) {
        catalogs[id] = nil
        currentModes[id] = nil
        presets[id] = nil
    }

    /// Resolution catalog for the mode target `target` (the HiDPI helper while HiDPI mirroring is active).
    func catalog(for target: DisplayID, general: GeneralSettings, favorites: [String]) -> ResolutionCatalog {
        let info = AppState.shared.display(target)
        let key = CatalogKey(info: info, filter: ModeFilter(general), favorites: favorites, generation: generation)
        if let cached = catalogs[target], cached.key == key { return cached.catalog }
        let modes = Services.display?.modes(for: target, includeHidden: general.showHiddenModes) ?? []
        let catalog = ResolutionCatalog.build(modes: modes, current: currentMode(for: target), filter: key.filter, favorites: favorites)
        catalogs[target] = (key, catalog)
        return catalog
    }

    /// Current mode of `target` as reported by the display service (falls back to the published snapshot).
    func currentMode(for target: DisplayID) -> DisplayMode? {
        let info = AppState.shared.display(target)
        if let cached = currentModes[target], cached.info == info, cached.generation == generation { return cached.mode }
        let mode = Services.display?.currentMode(for: target) ?? info?.currentMode
        currentModes[target] = (info, generation, mode)
        return mode
    }

    /// Reference presets. Queried for every physical display (not only those flagged `hasXDRPresets`, so
    /// the menu does not depend on that flag), at most once per display snapshot and popover opening.
    func presets(for info: DisplayInfo) -> [DisplayPresetInfo] {
        switch info.kind {
        case .builtIn, .external, .unknown:
            guard !info.isOwnVirtual else { return [] }
        case .virtual, .sidecar, .airPlay:
            return []
        }
        if let cached = presets[info.id], cached.info == info, cached.generation == generation { return cached.presets }
        let list = Services.display?.presets(for: info.id) ?? []
        presets[info.id] = (info, generation, list)
        return list
    }
}

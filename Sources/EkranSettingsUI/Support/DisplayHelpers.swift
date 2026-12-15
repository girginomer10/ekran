import AppKit
import CoreGraphics
import EkranCore

// MARK: - AppState conveniences

extension AppState {
    /// ID of the main display (falls back to CoreGraphics before the display service published anything).
    var mainDisplayID: DisplayID {
        displays.first(where: \.isMain)?.id ?? CGMainDisplayID()
    }

    /// The main display as shown in UI lists (never a HiDPI helper).
    var mainVisibleDisplay: DisplayInfo? {
        let visible = visibleDisplays
        return visible.first(where: { isEffectivelyMain($0) }) ?? visible.first
    }

    /// The mode currently shown for a display (the helper's mode while HiDPI mirroring is active).
    func effectiveMode(of info: DisplayInfo) -> DisplayMode? {
        if let helper = hiDPIMirrors[info.id], let mode = display(helper)?.currentMode { return mode }
        return info.currentMode
    }

    /// The display a display mirrors as the user sees it: nil for its own HiDPI helper, and the physical owner
    /// when it mirrors another display's HiDPI helper.
    func userMirrorMaster(of info: DisplayInfo) -> DisplayID? {
        guard let master = info.mirrorMaster else { return nil }
        if hiDPIMirrors[info.id] == master { return nil }
        if let owner = hiDPIMirrors.first(where: { $0.value == master })?.key { return owner }
        return master
    }

    /// Displays (excluding HiDPI helpers) that mirror `id` (directly or through its HiDPI helper).
    func mirrors(of id: DisplayID) -> [DisplayInfo] {
        var masters: Set<DisplayID> = [id]
        if let helper = hiDPIMirrors[id] { masters.insert(helper) }
        return visibleDisplays.filter { display in
            guard display.id != id, let master = display.mirrorMaster else { return false }
            return masters.contains(master)
        }
    }

    /// Short "2560 × 1440 · 120 Hz" description of a display's current mode.
    func modeSummary(of info: DisplayInfo) -> String {
        guard let mode = effectiveMode(of: info) else {
            return Format.resolution(Int(info.bounds.width), Int(info.bounds.height))
        }
        var text = mode.resolutionLabel
        if mode.refreshRate > 0 { text += " · " + mode.refreshLabel }
        return text
    }
}

// MARK: - Known displays (connected, disconnected and remembered)

/// A display the user can pick in rules / hotkeys, even if it is not connected right now.
struct KnownDisplay: Identifiable, Hashable {
    let key: DisplayKey
    let name: String
    let displayID: DisplayID?
    var id: DisplayKey { key }
    var isConnected: Bool { displayID != nil }

    /// Name with a "(not connected)" suffix for displays that are offline.
    var menuLabel: String { isConnected ? name : "\(name) (not connected)" }
}

enum KnownDisplays {
    /// Connected displays first, then soft-disconnected ones, then displays remembered in settings/presets.
    static func list(state: AppState, settings: AppSettings, including extra: [DisplayKey] = []) -> [KnownDisplay] {
        var result: [KnownDisplay] = []
        var seen = Set<DisplayKey>()
        func add(_ key: DisplayKey, _ name: String, _ id: DisplayID?) {
            guard !seen.contains(key) else { return }
            seen.insert(key)
            result.append(KnownDisplay(key: key, name: name, displayID: id))
        }
        for info in state.visibleDisplays {
            add(info.key, state.displayName(info), info.id)
        }
        for disconnected in state.disconnectedDisplays {
            add(disconnected.key, alias(for: disconnected.key, settings: settings) ?? disconnected.name, nil)
        }
        for (key, display) in settings.displays.sorted(by: { $0.key < $1.key }) {
            if let alias = display.alias, !alias.isEmpty { add(key, alias, nil) }
        }
        for preset in settings.presets {
            for (key, snapshot) in preset.displays.sorted(by: { $0.key < $1.key }) {
                add(key, snapshot.name ?? fallbackName(for: key), nil)
            }
        }
        for key in extra {
            add(key, name(for: key, state: state, settings: settings), nil)
        }
        return result
    }

    /// Best available name for a display key.
    static func name(for key: DisplayKey, state: AppState, settings: AppSettings) -> String {
        if let info = state.display(key: key) { return state.displayName(info) }
        if let alias = alias(for: key, settings: settings) { return alias }
        if let disconnected = state.disconnectedDisplays.first(where: { $0.key == key }) { return disconnected.name }
        for preset in settings.presets {
            if let name = preset.displays[key]?.name, !name.isEmpty { return name }
        }
        return fallbackName(for: key)
    }

    private static func alias(for key: DisplayKey, settings: AppSettings) -> String? {
        guard let alias = settings.displays[key]?.alias, !alias.isEmpty else { return nil }
        return alias
    }

    private static func fallbackName(for key: DisplayKey) -> String {
        "Display \(key.rawValue.prefix(8))"
    }
}

// MARK: - Resolution catalog

enum ResolutionCatalog {
    /// Widths (of the long side) commonly used for scaled "looks like" resolutions.
    private static let commonLongSides: [Int] = [
        7680, 6720, 6016, 5760, 5120, 4608, 4096, 3840, 3584, 3456, 3360, 3200, 3072, 3008, 2880, 2560, 2304,
        2240, 2048, 1920, 1792, 1728, 1680, 1600, 1512, 1440, 1366, 1344, 1280, 1152, 1024, 960, 896, 800, 768, 640,
    ]

    /// "Looks like" sizes with the aspect ratio of `native`, no larger than it, largest first.
    static func lookAlike(native: ResolutionSize, includeNative: Bool = true) -> [ResolutionSize] {
        guard native.width > 0, native.height > 0 else { return [] }
        let portrait = native.height > native.width
        let long = portrait ? native.height : native.width
        let short = portrait ? native.width : native.height
        let ratio = Double(long) / Double(short)
        let minimumLong = max(640, long / 4)
        var byLong: [Int: ResolutionSize] = [:]

        func add(_ candidate: Int) {
            guard candidate >= minimumLong, candidate <= long else { return }
            if candidate == long && !includeNative { return }
            var side = Int((Double(candidate) / ratio).rounded())
            if side % 2 == 1 { side -= 1 }
            guard side > 0 else { return }
            if candidate == long { side = short }
            byLong[candidate] = portrait ? ResolutionSize(width: side, height: candidate) : ResolutionSize(width: candidate, height: side)
        }

        for candidate in commonLongSides { add(candidate) }
        for eighths in 4...8 {
            var candidate = long * eighths / 8
            if candidate % 2 == 1 { candidate -= 1 }
            add(eighths == 8 ? long : candidate)
        }
        return byLong.values.sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// Native pixel resolution of a display from its mode list (falls back to the current mode / bounds).
    static func nativeResolution(modes: [DisplayMode], info: DisplayInfo?) -> ResolutionSize? {
        let visible = modes.filter { !$0.isHidden }
        if let native = visible.first(where: { $0.isNative && !$0.isHiDPI }) ?? modes.first(where: { $0.isNative && !$0.isHiDPI }) {
            return ResolutionSize(width: native.pixelWidth, height: native.pixelHeight)
        }
        if let native = visible.first(where: \.isNative) ?? modes.first(where: \.isNative) {
            return ResolutionSize(width: native.pixelWidth, height: native.pixelHeight)
        }
        if let largest = (visible.isEmpty ? modes : visible).max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            return ResolutionSize(width: largest.pixelWidth, height: largest.pixelHeight)
        }
        if let current = info?.currentMode {
            return ResolutionSize(width: current.pixelWidth, height: current.pixelHeight)
        }
        if let info, info.bounds.width > 0 {
            return ResolutionSize(width: Int(info.bounds.width), height: Int(info.bounds.height))
        }
        return nil
    }
}

// MARK: - DDC input source names

extension DisplaySettings {
    /// The user's name for a DDC input source value (keys are stored as "17", "0x11" or "0x11" lowercase), or nil.
    func inputSourceName(for raw: UInt16) -> String? {
        let names = inputSourceNames
        let name = names[String(raw)] ?? names[Format.hex(raw)] ?? names[String(format: "0x%02x", raw)]
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return name
    }
}

// MARK: - Mode specs

enum ModeSpecs {
    /// Distinct desktop-usable mode specs of a display's mode target (the HiDPI helper while HiDPI is active),
    /// in the display service's order (largest first, HiDPI first, highest refresh first).
    static func specs(forDisplay id: DisplayID, state: AppState) -> [DisplayModeSpec] {
        guard let service = Services.display else { return [] }
        var seen = Set<DisplayModeSpec>()
        var result: [DisplayModeSpec] = []
        for mode in service.modes(for: state.modeTarget(for: id), includeHidden: false) where mode.isUsableForDesktopGUI {
            let spec = mode.spec
            if seen.insert(spec).inserted { result.append(spec) }
        }
        return result
    }

    /// Distinct specs offered by any of `ids`, sorted like a single display's list.
    static func specs(forDisplays ids: [DisplayID], state: AppState) -> [DisplayModeSpec] {
        var seen = Set<DisplayModeSpec>()
        var result: [DisplayModeSpec] = []
        for id in ids {
            for spec in Self.specs(forDisplay: id, state: state) where seen.insert(spec).inserted {
                result.append(spec)
            }
        }
        return result.sorted { a, b in
            if a.width != b.width { return a.width > b.width }
            if a.height != b.height { return a.height > b.height }
            if a.hiDPI != b.hiDPI { return a.hiDPI }
            return (a.refreshRate ?? 0) > (b.refreshRate ?? 0)
        }
    }
}

// MARK: - Hotkey action helpers

extension HotkeyAction {
    /// The display parameter of display-scoped actions (`.some(nil)` = display under the mouse); nil for other actions.
    var displayParameter: DisplayKey?? {
        switch self {
        case .brightnessUp(let key), .brightnessDown(let key), .contrastUp(let key), .contrastDown(let key),
             .volumeUp(let key), .volumeDown(let key), .toggleMute(let key), .toggleXDR(let key), .toggleHDR(let key),
             .togglePIP(let key), .toggleHiDPIMirror(let key), .nextResolution(let key), .previousResolution(let key),
             .disconnectDisplay(let key), .toggleBlackout(let key), .setMainDisplay(let key), .rotate(let key),
             .setInputSource(let key, _), .setPowerMode(let key, _), .setResolution(let key, _):
            return .some(key)
        case .brightnessUpAll, .brightnessDownAll, .toggleVirtualScreen, .applyPreset, .reconnectAllDisplays,
             .identifyDisplays, .openMenu, .openSettings, .stopMirroring, .stopAllStreams, .restoreSystemColors,
             .toggleProtection:
            return nil
        }
    }

    var isDisplayScoped: Bool { displayParameter != nil }

    /// Copy of a display-scoped action targeting another display, keeping its other parameters
    /// (unchanged for actions without a display).
    func with(display key: DisplayKey?) -> HotkeyAction {
        switch self {
        case .brightnessUp: return .brightnessUp(key)
        case .brightnessDown: return .brightnessDown(key)
        case .contrastUp: return .contrastUp(key)
        case .contrastDown: return .contrastDown(key)
        case .volumeUp: return .volumeUp(key)
        case .volumeDown: return .volumeDown(key)
        case .toggleMute: return .toggleMute(key)
        case .toggleXDR: return .toggleXDR(key)
        case .toggleHDR: return .toggleHDR(key)
        case .togglePIP: return .togglePIP(key)
        case .toggleHiDPIMirror: return .toggleHiDPIMirror(key)
        case .nextResolution: return .nextResolution(key)
        case .previousResolution: return .previousResolution(key)
        case .disconnectDisplay: return .disconnectDisplay(key)
        case .toggleBlackout: return .toggleBlackout(key)
        case .setMainDisplay: return .setMainDisplay(key)
        case .rotate: return .rotate(key)
        case .setInputSource(_, let value): return .setInputSource(key, value)
        case .setPowerMode(_, let mode): return .setPowerMode(key, mode)
        case .setResolution(_, let spec): return .setResolution(key, spec)
        case .brightnessUpAll, .brightnessDownAll, .toggleVirtualScreen, .applyPreset, .reconnectAllDisplays,
             .identifyDisplays, .openMenu, .openSettings, .stopMirroring, .stopAllStreams, .restoreSystemColors,
             .toggleProtection:
            return self
        }
    }

    var symbolName: String {
        switch self {
        case .brightnessUp, .brightnessUpAll: return "sun.max"
        case .brightnessDown, .brightnessDownAll: return "sun.min"
        case .contrastUp, .contrastDown: return "circle.lefthalf.filled"
        case .volumeUp: return "speaker.wave.3"
        case .volumeDown: return "speaker.wave.1"
        case .toggleMute: return "speaker.slash"
        case .toggleXDR: return "sun.max.trianglebadge.exclamationmark"
        case .toggleHDR: return "camera.filters"
        case .togglePIP: return "pip"
        case .toggleVirtualScreen: return "rectangle.dashed"
        case .toggleHiDPIMirror: return "sparkles.rectangle.stack"
        case .nextResolution: return "arrow.up.left.and.arrow.down.right"
        case .previousResolution: return "arrow.down.right.and.arrow.up.left"
        case .applyPreset: return "square.stack.3d.up"
        case .disconnectDisplay: return "display.trianglebadge.exclamationmark"
        case .reconnectAllDisplays: return "arrow.triangle.2.circlepath"
        case .toggleBlackout: return "moon"
        case .setMainDisplay: return "menubar.rectangle"
        case .rotate: return "rotate.right"
        case .identifyDisplays: return "number.square"
        case .openMenu: return "menubar.arrow.down.rectangle"
        case .openSettings: return "gearshape"
        case .setInputSource: return "cable.connector"
        case .setPowerMode: return "power"
        case .setResolution: return "aspectratio"
        case .stopMirroring: return "rectangle.on.rectangle.slash"
        case .stopAllStreams: return "pip.remove"
        case .restoreSystemColors: return "paintpalette"
        case .toggleProtection: return "lock.shield"
        }
    }
}

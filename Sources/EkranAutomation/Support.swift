import Foundation
import CoreGraphics
import EkranCore

/// Log category of this module.
let automationLog = "automation"

// MARK: - Display lookup (MAIN THREAD — reads AppState)

/// Queries over AppState shared by presets, protection, rules, hotkeys and commands.
enum Displays {
    static var state: AppState { AppState.shared }

    /// True once every service this module talks to has been registered.
    static var servicesReady: Bool {
        Services.display != nil && Services.brightness != nil && Services.color != nil
            && Services.virtualScreens != nil && Services.stream != nil && Services.ddc != nil
    }

    static var mainInfo: DisplayInfo? { state.displays.first(where: \.isMain) }

    /// The main display (CGMainDisplayID when AppState is not populated yet).
    static var mainID: DisplayID { mainInfo?.id ?? CGMainDisplayID() }

    static var helperIDs: Set<DisplayID> { state.hiDPIHelperIDs }

    static func isHelper(_ id: DisplayID) -> Bool { state.hiDPIMirrors.values.contains(id) }

    /// Maps a HiDPI helper virtual display to the physical display it serves (identity otherwise).
    static func physical(for id: DisplayID) -> DisplayID { state.physicalDisplay(for: id) }

    /// The display representing `id` in the arrangement: the HiDPI helper while HiDPI mirroring is active.
    static func arrangementMember(for id: DisplayID) -> DisplayID { state.arrangementTarget(for: id) }

    /// The display whose pixels are shown on `id` (its HiDPI helper, its mirror master, or itself): the capture
    /// source for Picture in Picture / streaming and the place to show an OSD.
    static func contentSource(for id: DisplayID) -> DisplayID { state.captureSource(for: id) }

    /// True while a floating Picture in Picture window of the display `id` is live: starting, running or restarting
    /// (StreamSessionInfo.isLive, the same rule StreamServicing.togglePIP uses). Window PIPs do not count.
    static func hasDisplayPIP(_ id: DisplayID) -> Bool {
        let source = contentSource(for: id)
        return state.streamSessions.contains { !$0.isWindowSession && $0.isPIP && $0.isLive && $0.sourceDisplayID == source }
    }

    /// True when brightness requests for `id` are honored: it has a brightness backend, or its backend is still being
    /// discovered (the brightness service keeps the request and applies it once the backend is known). The ONE check
    /// before setting brightness; `backend(for:) != .none` would drop requests for a display that waits for DDC.
    static func canControlBrightness(_ id: DisplayID) -> Bool {
        Services.brightness?.canControlBrightness(for: id) ?? false
    }

    /// Ekran's own virtual screens and HiDPI helpers: they have no signal to lose, so no mode can leave them dark.
    static func isOwnVirtual(_ info: DisplayInfo) -> Bool {
        info.isOwnVirtual || state.isOwnVirtualScreen(info.id) || isHelper(info.id)
    }

    /// True when `id` mirrors another display that is not its own HiDPI helper.
    static func isRegularMirror(_ info: DisplayInfo) -> Bool { !state.isIndependent(info) }

    /// Displays shown to the user (HiDPI helpers excluded).
    static var userDisplays: [DisplayInfo] { state.visibleDisplays }

    /// Visible displays that are not mirrors (a display mirroring its own HiDPI helper counts as independent).
    static var independentDisplays: [DisplayInfo] { state.visibleDisplays.filter { state.isIndependent($0) } }

    /// A visible, not blacked-out display other than `id` (to show an OSD about `id` on), if any.
    static func otherVisibleDisplay(than id: DisplayID) -> DisplayID? {
        independentDisplays.first { $0.id != id && !Services.color.isBlackedOut($0.id) }?.id
    }

    /// Number of physical (non-virtual) displays in `list`.
    static func physicalCount(_ list: [DisplayInfo]) -> Int { list.filter { $0.kind != .virtual }.count }

    static func name(_ id: DisplayID) -> String { state.displayName(id) }
    static func name(_ info: DisplayInfo) -> String { state.displayName(info) }

    /// Best available name for a key (alias, online name, soft-disconnected name, or the key itself).
    static func name(forKey key: DisplayKey) -> String {
        if let info = state.display(key: key) { return state.displayName(info) }
        if let alias = SettingsStore.shared.settings.displays[key]?.alias, !alias.isEmpty { return alias }
        if let d = state.disconnectedDisplays.first(where: { $0.key == key }) { return d.name }
        return "Display \(key.rawValue.prefix(8))"
    }

    /// Resolves an optional key the way hotkeys do (nil → display under the mouse), mapping HiDPI helpers
    /// to their physical display. Throws a user-facing error when a specific display is offline.
    static func resolve(_ key: DisplayKey?) throws -> DisplayID {
        if let key {
            guard let info = state.display(key: key) else {
                throw EkranError("\(name(forKey: key)) is not connected.")
            }
            return physical(for: info.id)
        }
        return physical(for: DisplayGeometry.displayUnderMouse())
    }

    /// Online display or a user-facing error.
    static func info(_ id: DisplayID) throws -> DisplayInfo {
        guard let info = state.display(id) else { throw EkranError("Display \(id) is not connected.") }
        return info
    }

    /// Throws a user-facing error unless DDC/CI is available on `id`. `consequence` completes the sentence
    /// "DDC/CI is not available on <name>, so …".
    static func requireDDC(_ id: DisplayID, _ consequence: String) throws {
        guard !Services.ddc.isAvailable(for: id) else { return }
        if !Services.ddc.hasCompletedInitialScan {
            throw EkranError("Ekran is still looking for DDC/CI monitors. Try again in a moment.")
        }
        throw EkranError("DDC/CI is not available on \(name(id)), so \(consequence).")
    }

    /// Key of the display currently acting as main, mapped to the physical display for HiDPI helpers.
    static var mainPhysicalKey: DisplayKey? {
        guard let main = mainInfo else { return nil }
        return state.display(physical(for: main.id))?.key ?? main.key
    }

    // MARK: HiDPI mirroring

    /// True when `id` currently shows its HiDPI helper (mirroring is fully set up).
    static func isHiDPIActive(_ id: DisplayID) -> Bool {
        guard let helper = Services.virtualScreens?.hiDPIMirrorHelper(for: id) else { return false }
        return state.display(id)?.mirrorMaster == helper
    }

    /// The virtual screen service sets HiDPI mirroring up asynchronously (helper screen → mode → mirror →
    /// position fix-ups, and deferred rebuilds). True once setup finishes and `id` mirrors its helper, or once
    /// the setup ended without a helper (the service reports failures itself).
    static func hiDPISetupSettled(_ id: DisplayID) -> Bool {
        guard state.display(id) != nil else { return true }
        if state.pendingHiDPISetups.contains(id) { return false }
        guard Services.virtualScreens?.hiDPIMirrorHelper(for: id) != nil else { return true }
        return isHiDPIActive(id)
    }

    /// True while the virtual screen service is still setting HiDPI mirroring up for some display.
    static var hiDPISetupPending: Bool {
        !state.pendingHiDPISetups.isEmpty || state.hiDPIMirrors.keys.contains { !hiDPISetupSettled($0) }
    }

    /// Changes the "looks like" size of an active HiDPI mirror: selects the mode on the helper screen when it
    /// offers that size, otherwise saves the size in the HiDPI preference, which makes the virtual screen service
    /// switch or rebuild the helper. Returns true when the mode was selected right away.
    @discardableResult
    static func setHiDPISize(width: Int, height: Int, refreshRate: Double?, for id: DisplayID) throws -> Bool {
        guard let info = state.display(id) else { throw EkranError("Display \(id) is not connected.") }
        guard let helper = Services.virtualScreens.hiDPIMirrorHelper(for: id), isHiDPIActive(id) else {
            throw EkranError("HiDPI mirroring of \(name(info)) is not ready yet. Try again in a moment.")
        }
        let spec = DisplayModeSpec(width: width, height: height, hiDPI: true, refreshRate: refreshRate)
        if spec.bestMatch(in: Services.display.modes(for: helper, includeHidden: true)) != nil {
            try Services.display.setMode(matching: spec, for: helper)
            return true
        }
        SettingsStore.shared.updateDisplay(info.key) { settings in
            var config = settings.hiDPIMirror ?? HiDPIMirrorConfig()
            config.enabled = true
            config.width = width
            config.height = height
            settings.hiDPIMirror = config
        }
        Log.info(automationLog, "HiDPI helper of \(name(info)) has no \(width)x\(height) mode; asked the virtual screen service to switch it")
        return false
    }
}

// MARK: - DDC input names

enum InputNames {
    /// The user's name for an input source value (DisplaySettings.inputSourceNames, keyed by the decimal value;
    /// hex spellings are accepted too), otherwise the MCCS name ("HDMI 1") or "Input 0xNN".
    static func name(for raw: UInt16, key: DisplayKey) -> String {
        let names = SettingsStore.shared.displaySettings(for: key).inputSourceNames
        for candidate in [String(raw), String(format: "0x%02X", raw), String(format: "0x%02x", raw), String(format: "%02X", raw)] {
            if let alias = names[candidate]?.trimmed, !alias.isEmpty { return alias }
        }
        return DDCInputSource.name(for: raw)
    }
}

// MARK: - OSD

enum OSD {
    /// Shows text on `id` (the display's content source when it is a mirror); main display when nil.
    static func text(_ text: String, symbol: String?, on id: DisplayID? = nil) {
        guard let osd = Services.osd else { return }
        let target = id.map { Displays.contentSource(for: $0) } ?? Displays.mainID
        osd.showText(text, symbol: symbol, on: target)
    }

    /// Shows a level HUD (value 0...1).
    static func level(_ kind: OSDKind, _ value: Double, on id: DisplayID) {
        guard let osd = Services.osd else { return }
        osd.show(kind, value: value.isFinite ? value.clamped(to: 0...1) : 0, on: Displays.contentSource(for: id))
    }
}

// MARK: - Color profiles

enum ProfilePaths {
    /// Normalized comparison of two ICC profile paths (symlinks, "..", trailing slashes).
    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return normalize(a) == normalize(b)
    }

    static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Finds an installed profile by path, or describes the file directly if it exists elsewhere.
    static func profile(atPath path: String) -> ColorProfileInfo? {
        if let match = Services.color?.availableProfiles().first(where: { same($0.path, path) }) { return match }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return ColorProfileInfo(name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, path: path)
    }
}

// MARK: - Formatting

enum Format {
    /// "40%"
    static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    /// 0...1 → 0...100 rounded to one decimal (JSON).
    static func percentNumber(_ value: Double) -> Double { (value * 1000).rounded() / 10 }

    /// "2560×1440 @ 60 Hz HiDPI"
    static func mode(_ mode: DisplayMode) -> String {
        var s = "\(mode.width)×\(mode.height)"
        if mode.refreshRate > 0 { s += " @ \(mode.refreshLabel)" }
        if mode.isHiDPI { s += " HiDPI" }
        return s
    }

    static func boost(_ factor: Double) -> String { String(format: "%.2f×", factor) }

    static func onOff(_ value: Bool) -> String { value ? "on" : "off" }

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static let isoFormatter = ISO8601DateFormatter()
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

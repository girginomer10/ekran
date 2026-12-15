import Foundation

/// Service locator. The app target registers concrete implementations at launch (before any start()).
/// Accessing a service before registration crashes — only do cross-service work from start() or later.
public enum Services {
    public static var display: DisplayServicing!
    public static var ddc: DDCServicing!
    public static var virtualScreens: VirtualScreenServicing!
    public static var color: ColorServicing!
    public static var brightness: BrightnessServicing!
    public static var stream: StreamServicing!
    public static var keyboard: KeyboardServicing!
    public static var osd: OSDServicing!
    public static var automation: AutomationServicing!
    public static var ui: UIRouting!

    /// All services in start order.
    public static var all: [EkranService] {
        let list: [EkranService?] = [display, ddc, virtualScreens, color, brightness, stream, osd, keyboard, automation]
        return list.compactMap { $0 }
    }

    public static func startAll() {
        for service in all {
            Log.info("app", "Starting \(type(of: service))")
            service.start()
        }
    }

    public static func stopAll() {
        for service in all.reversed() {
            Log.info("app", "Stopping \(type(of: service))")
            service.stop()
        }
    }

    /// Resolves an optional DisplayKey to a display ID (nil → display under the mouse, else main).
    /// Resolves an optional display key; nil means the display under the mouse. Always returns the PHYSICAL display
    /// (a HiDPI helper under the mouse is mapped back to its panel; use AppState.modeTarget(for:) for modes/capture).
    public static func resolveDisplay(_ key: DisplayKey?) -> DisplayID? {
        let state = AppState.shared
        if let key {
            return state.display(key: key)?.id
        }
        return state.physicalDisplay(for: DisplayGeometry.displayUnderMouse())
    }

    /// Resolves the target(s) for brightness keys / unscoped actions according to KeyboardSettings.brightnessKeysTarget.
    /// Returns physical displays only (HiDPI helpers are mapped to their panels; regular mirrors are skipped for
    /// "all displays" because their master is adjusted instead).
    public static func keyTargetDisplays() -> [DisplayID] {
        let state = AppState.shared
        let ids: [DisplayID]
        switch SettingsStore.shared.settings.keyboard.brightnessKeysTarget {
        case .allDisplays:
            ids = state.visibleDisplays.filter { state.isIndependent($0) }.map(\.id)
        case .mainDisplay:
            ids = [state.displays.first(where: \.isMain)?.id ?? DisplayGeometry.displayUnderMouse()]
        case .displayWithFocusedWindow:
            ids = [DisplayGeometry.displayWithKeyWindow() ?? DisplayGeometry.displayUnderMouse()]
        case .displayUnderMouse:
            ids = [DisplayGeometry.displayUnderMouse()]
        }
        var seen = Set<DisplayID>()
        return ids.map { state.physicalDisplay(for: $0) }.filter { seen.insert($0).inserted }
    }
}

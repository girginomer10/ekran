import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

/// Log category used by every file of this module.
let colorLog = "color"

// MARK: - Locking

/// A value protected by a lock. Used for state shared between the main thread, the gamma queue
/// and callers on arbitrary threads (the service contract allows calls from any thread).
final class LockedBox<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func read<R>(_ body: (Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(value)
    }

    @discardableResult
    func write<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

// MARK: - Distributed notifications

/// Selector-based observer for distributed notifications with `.deliverImmediately`.
/// NSApplication suspends ordinary distributed-notification delivery while the app is inactive — and a
/// menu bar app is inactive almost all the time — so block-based observers would fire late.
final class DistributedNotificationRelay: NSObject {
    private let handler: (Notification.Name) -> Void

    init(names: [Notification.Name], handler: @escaping (Notification.Name) -> Void) {
        self.handler = handler
        super.init()
        let center = DistributedNotificationCenter.default()
        for name in names {
            center.addObserver(self, selector: #selector(received(_:)), name: name, object: nil,
                               suspensionBehavior: .deliverImmediately)
        }
    }

    @objc private func received(_ notification: Notification) {
        handler(notification.name)
    }

    func invalidate() {
        DistributedNotificationCenter.default().removeObserver(self)
    }
}

// MARK: - Settings snapshot

/// The part of AppSettings the color service needs, mirrored so it can be read off the main thread.
/// Updated synchronously from SettingsStore.didChange, i.e. as soon as the store holds new settings.
struct ColorSettingsSnapshot: Equatable {
    var dimmingMethod: SoftwareDimmingMethod = .gamma
    var xdrMethod: XDRUpscalingMethod = .overlay
    var xdrMaxBoost: Double = 2
    var minimumSoftwareBrightness: Double = VisibilityFloor.defaultMinimumLevel
    var restoreColorsOnQuit: Bool = true
    var adjustments: [DisplayKey: ColorAdjustment] = [:]
    var xdrDisallowed: Set<DisplayKey> = []

    init() {}

    init(_ settings: AppSettings) {
        dimmingMethod = settings.brightness.softwareDimmingMethod
        xdrMethod = settings.brightness.xdrMethod
        xdrMaxBoost = settings.brightness.xdrMaxBoost
        minimumSoftwareBrightness = settings.brightness.minimumSoftwareBrightness
        restoreColorsOnQuit = settings.general.restoreColorsOnQuit
        for (key, display) in settings.displays {
            adjustments[key] = display.colorAdjustment
            if !display.xdrAllowed { xdrDisallowed.insert(key) }
        }
    }

    func adjustment(for key: DisplayKey) -> ColorAdjustment { adjustments[key] ?? .identity }
    func xdrAllowed(for key: DisplayKey) -> Bool { !xdrDisallowed.contains(key) }

    /// Upper bound for the XDR factor from settings (documented range 1.1...4).
    var effectiveXDRMaxBoost: Double {
        xdrMaxBoost.isFinite ? xdrMaxBoost.clamped(to: 1...8) : 2
    }

    /// Floor for software dimming, also bounding how far color gains may darken a display (an imported or
    /// hand-edited settings file cannot push it outside the documented range) — never render a black screen.
    var effectiveMinimumSoftwareBrightness: Double {
        VisibilityFloor.minimumLevel(minimumSoftwareBrightness)
    }
}

// MARK: - Visibility floor

/// Limits that keep color adjustments and software dimming from making a display unreadable: the user must always
/// be able to see the screen well enough to undo a change.
enum VisibilityFloor {
    /// Color gains alone never take the brightest channel below this.
    static let colorGainPeak = 0.1
    /// BrightnessSettings.minimumSoftwareBrightness: documented range and default.
    static let minimumLevelRange: ClosedRange<Double> = 0.02...0.5
    static let defaultMinimumLevel = 0.08

    /// A minimum level from settings, forced into the documented range (NaN / infinity fall back to the default).
    static func minimumLevel(_ value: Double) -> Double {
        value.isFinite ? value.clamped(to: minimumLevelRange) : defaultMinimumLevel
    }
}

// MARK: - Displays

enum DisplayList {
    /// Every online display (includes hardware-mirror members and sleeping displays — each physical
    /// display has its own transfer table).
    static func online() -> [DisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

enum DisplayClassifier {
    /// Best-effort classification for displays AppState does not list (yet).
    static func kind(of id: DisplayID) -> DisplayKind {
        if CGDisplayIsBuiltin(id) != 0 { return .builtIn }
        if CGDisplayVendorNumber(id) == EkranApp.virtualVendorID { return .virtual }
        if let dictionary = EKCoreDisplayCopyInfoDictionary(id), let info = (dictionary as NSDictionary) as? [String: Any] {
            if flag(info["kCGDisplayIsVirtualDevice"]) { return .virtual }
            if flag(info["kCGDisplayIsAirPlay"]) { return .airPlay }
        }
        return .external
    }

    private static func flag(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        return (value as? Bool) ?? false
    }
}

/// NSScreen lookups (main actor only).
@MainActor
enum ScreenLookup {
    /// The screen showing `id`: its own NSScreen, or the mirror master's screen for hardware-mirror members
    /// (a mirror set is represented by a single NSScreen; windows placed on it appear on every member).
    static func screen(for id: DisplayID) -> NSScreen? {
        let screens = NSScreen.screens
        if let own = screens.first(where: { $0.displayID == id }) { return own }
        let master = CGDisplayMirrorsDisplay(id)
        if master != kCGNullDirectDisplay, let mirrored = screens.first(where: { $0.displayID == master }) { return mirrored }
        return nil
    }

    /// NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue (1 = SDR only); nil when the display has no screen.
    static func potentialHeadroom(for id: DisplayID) -> Double? {
        guard let screen = screen(for: id) else { return nil }
        let value = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        return value.isFinite ? max(1, value) : 1
    }
}

// MARK: - Color adjustment ranges

extension ColorAdjustment {
    /// Every field clamped to its documented range; NaN / infinity fall back to neutral.
    var sanitized: ColorAdjustment {
        func clamp(_ value: Double, _ range: ClosedRange<Double>, _ neutral: Double) -> Double {
            value.isFinite ? value.clamped(to: range) : neutral
        }
        var result = self
        result.contrast = clamp(contrast, 0.5...1.5, 1)
        result.gamma = clamp(gamma, 0.3...3.0, 1)
        result.redGain = clamp(redGain, 0...1, 1)
        result.greenGain = clamp(greenGain, 0...1, 1)
        result.blueGain = clamp(blueGain, 0...1, 1)
        result.temperature = clamp(temperature, 1900...10000, 6500)
        result.blackLevel = clamp(blackLevel, 0...0.3, 0)
        return result
    }
}

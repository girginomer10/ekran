import Foundation

/// Everything the user can configure. Persisted as JSON by SettingsStore (missing keys fall back to defaults).
public struct AppSettings: Codable, Equatable, Sendable {
    public var general: GeneralSettings
    public var brightness: BrightnessSettings
    public var keyboard: KeyboardSettings
    public var osd: OSDSettings
    public var pip: PIPOptions
    public var protection: ProtectionSettings
    /// Per-display preferences keyed by DisplayKey.
    public var displays: [DisplayKey: DisplaySettings]
    public var virtualScreens: [VirtualScreenConfig]
    public var presets: [ConfigurationPreset]
    public var rules: [AutomationRule]
    public var hotkeys: [HotkeyBinding]

    public init(general: GeneralSettings = GeneralSettings(), brightness: BrightnessSettings = BrightnessSettings(),
                keyboard: KeyboardSettings = KeyboardSettings(), osd: OSDSettings = OSDSettings(), pip: PIPOptions = PIPOptions(),
                protection: ProtectionSettings = ProtectionSettings(), displays: [DisplayKey: DisplaySettings] = [:],
                virtualScreens: [VirtualScreenConfig] = [], presets: [ConfigurationPreset] = [], rules: [AutomationRule] = [],
                hotkeys: [HotkeyBinding] = HotkeyBinding.defaults) {
        self.general = general
        self.brightness = brightness
        self.keyboard = keyboard
        self.osd = osd
        self.pip = pip
        self.protection = protection
        self.displays = displays
        self.virtualScreens = virtualScreens
        self.presets = presets
        self.rules = rules
        self.hotkeys = hotkeys
    }
}

public enum MenuBarIconStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case display, sun, rectangles, displayHalf
    public var id: String { rawValue }
    public var symbolName: String {
        switch self {
        case .display: return "display"
        case .sun: return "sun.max"
        case .rectangles: return "rectangle.on.rectangle"
        case .displayHalf: return "display.2"
        }
    }
}

public struct GeneralSettings: Codable, Equatable, Sendable {
    public var launchAtLogin: Bool
    public var menuBarIcon: MenuBarIconStyle
    /// Sections shown in the menu bar popover.
    public var menuShowsBrightness: Bool
    public var menuShowsResolutions: Bool
    public var menuShowsVirtualScreens: Bool
    public var menuShowsPresets: Bool
    public var menuShowsQuickToggles: Bool
    public var menuShowsSidecar: Bool
    /// Include modes only reachable through private APIs in resolution lists.
    public var showHiddenModes: Bool
    /// Include non-HiDPI duplicates of HiDPI resolutions.
    public var showLowResolutionModes: Bool
    /// Hide modes not usable for desktop GUI / interlaced / TV modes.
    public var hideUnsafeModes: Bool
    /// Restore system gamma (ColorSync) when quitting.
    public var restoreColorsOnQuit: Bool
    /// Reconnect soft-disconnected displays when quitting (safety net).
    public var reconnectDisplaysOnQuit: Bool
    public var debugLogging: Bool
    /// Show one extra slider at the top of the menu that moves the brightness of every display together.
    public var menuShowsCombinedSlider: Bool
    /// Run state-changing ekran:// links (set, toggle, disconnect, preset …) without asking first. Off by default:
    /// any web page or app can open a URL, so Ekran asks before a link changes displays.
    public var allowURLCommandsWithoutConfirmation: Bool

    public init(launchAtLogin: Bool = false, menuBarIcon: MenuBarIconStyle = .display, menuShowsBrightness: Bool = true,
                menuShowsResolutions: Bool = true, menuShowsVirtualScreens: Bool = true, menuShowsPresets: Bool = true,
                menuShowsQuickToggles: Bool = true, menuShowsSidecar: Bool = true, showHiddenModes: Bool = false,
                showLowResolutionModes: Bool = false, hideUnsafeModes: Bool = true, restoreColorsOnQuit: Bool = true,
                reconnectDisplaysOnQuit: Bool = true, debugLogging: Bool = false, menuShowsCombinedSlider: Bool = false,
                allowURLCommandsWithoutConfirmation: Bool = false) {
        self.menuShowsCombinedSlider = menuShowsCombinedSlider
        self.allowURLCommandsWithoutConfirmation = allowURLCommandsWithoutConfirmation
        self.launchAtLogin = launchAtLogin
        self.menuBarIcon = menuBarIcon
        self.menuShowsBrightness = menuShowsBrightness
        self.menuShowsResolutions = menuShowsResolutions
        self.menuShowsVirtualScreens = menuShowsVirtualScreens
        self.menuShowsPresets = menuShowsPresets
        self.menuShowsQuickToggles = menuShowsQuickToggles
        self.menuShowsSidecar = menuShowsSidecar
        self.showHiddenModes = showHiddenModes
        self.showLowResolutionModes = showLowResolutionModes
        self.hideUnsafeModes = hideUnsafeModes
        self.restoreColorsOnQuit = restoreColorsOnQuit
        self.reconnectDisplaysOnQuit = reconnectDisplaysOnQuit
        self.debugLogging = debugLogging
    }
}

public struct BrightnessSettings: Codable, Equatable, Sendable {
    /// Continue dimming with software below the hardware minimum ("combined brightness").
    public var combinedBrightness: Bool
    /// Fraction (0.05...0.5) of the slider's low end dedicated to software dimming when combined.
    public var combinedSoftwareShare: Double
    /// Never dim the software part below this (avoids a black screen). 0.02...0.5
    public var minimumSoftwareBrightness: Double
    public var softwareDimmingMethod: SoftwareDimmingMethod
    public var smoothTransitions: Bool
    /// Seconds for animated changes.
    public var transitionDuration: Double
    /// Sync brightness: other displays follow the sync source (the built-in display unless syncSource is set).
    /// (Name kept for settings compatibility.)
    public var syncFromBuiltIn: Bool
    /// Displays that follow the sync source (empty = every other display with a brightness backend).
    public var syncTargets: [DisplayKey]
    /// The display whose brightness changes are followed when syncing (nil = the built-in display).
    public var syncSource: DisplayKey?
    /// Allow the unified slider/keys to continue into the XDR/HDR boost range.
    public var xdrInUnifiedRange: Bool
    public var xdrMethod: XDRUpscalingMethod
    /// Upper bound for the XDR boost factor (also capped by the display's EDR headroom). 1.1...4
    public var xdrMaxBoost: Double
    /// Re-read DDC values every N seconds (0 = never; reads can wake/flicker some monitors).
    public var ddcPollInterval: Double
    /// Restore the last brightness when a display connects / the app launches.
    public var restoreOnLaunch: Bool

    public init(combinedBrightness: Bool = true, combinedSoftwareShare: Double = 0.2, minimumSoftwareBrightness: Double = 0.08,
                softwareDimmingMethod: SoftwareDimmingMethod = .gamma, smoothTransitions: Bool = true, transitionDuration: Double = 0.2,
                syncFromBuiltIn: Bool = false, syncTargets: [DisplayKey] = [], xdrInUnifiedRange: Bool = true,
                xdrMethod: XDRUpscalingMethod = .overlay, xdrMaxBoost: Double = 2.0, ddcPollInterval: Double = 0,
                restoreOnLaunch: Bool = true, syncSource: DisplayKey? = nil) {
        self.syncSource = syncSource
        self.combinedBrightness = combinedBrightness
        self.combinedSoftwareShare = combinedSoftwareShare
        self.minimumSoftwareBrightness = minimumSoftwareBrightness
        self.softwareDimmingMethod = softwareDimmingMethod
        self.smoothTransitions = smoothTransitions
        self.transitionDuration = transitionDuration
        self.syncFromBuiltIn = syncFromBuiltIn
        self.syncTargets = syncTargets
        self.xdrInUnifiedRange = xdrInUnifiedRange
        self.xdrMethod = xdrMethod
        self.xdrMaxBoost = xdrMaxBoost
        self.ddcPollInterval = ddcPollInterval
        self.restoreOnLaunch = restoreOnLaunch
    }

    /// The ONE reading of `syncTargets` (service and Settings UI): the displays that follow `source`, or nil when every
    /// other display with a brightness backend follows. The source itself is never a target, so a list that would only
    /// hold the source also means "every other display".
    public func explicitSyncTargets(excluding source: DisplayKey?) -> Set<DisplayKey>? {
        var keys = Set(syncTargets)
        if let source { keys.remove(source) }
        return keys.isEmpty ? nil : keys
    }
}

public struct KeyboardSettings: Codable, Equatable, Sendable {
    /// Intercept the brightness / volume media keys (requires Accessibility permission).
    public var mediaKeysEnabled: Bool
    public var brightnessKeysTarget: KeyTarget
    /// Let macOS handle keys natively when the target is the built-in / an Apple display.
    public var passThroughForNativeDisplays: Bool
    /// Use DDC volume when the current audio output is a display (HDMI/DisplayPort audio).
    public var volumeKeysControlDisplays: Bool
    /// Steps for a full sweep (macOS uses 16).
    public var stepCount: Int
    /// Steps with ⌥⇧ held (macOS uses 64).
    public var fineStepCount: Int
    /// Treat F14/F15 (third-party keyboards) as brightness down/up.
    public var useF14F15ForBrightness: Bool

    public init(mediaKeysEnabled: Bool = true, brightnessKeysTarget: KeyTarget = .displayUnderMouse,
                passThroughForNativeDisplays: Bool = true, volumeKeysControlDisplays: Bool = true, stepCount: Int = 16,
                fineStepCount: Int = 64, useF14F15ForBrightness: Bool = false) {
        self.mediaKeysEnabled = mediaKeysEnabled
        self.brightnessKeysTarget = brightnessKeysTarget
        self.passThroughForNativeDisplays = passThroughForNativeDisplays
        self.volumeKeysControlDisplays = volumeKeysControlDisplays
        self.stepCount = stepCount
        self.fineStepCount = fineStepCount
        self.useF14F15ForBrightness = useF14F15ForBrightness
    }
}

public struct OSDSettings: Codable, Equatable, Sendable {
    public var style: OSDStyle
    public var position: OSDPosition
    /// Seconds before fading out.
    public var duration: Double
    public var scale: Double

    public init(style: OSDStyle = .custom, position: OSDPosition = .bottomCenter, duration: Double = 1.5, scale: Double = 1) {
        self.style = style
        self.position = position
        self.duration = duration
        self.scale = scale
    }
}

public struct ProtectionSettings: Codable, Equatable, Sendable {
    /// Re-apply each display's saved configuration when the system changes it (reconnect, wake, other apps).
    public var enabled: Bool
    public var protectMode: Bool
    public var protectRotation: Bool
    public var protectMainDisplay: Bool
    public var protectArrangement: Bool
    public var protectMirroring: Bool
    public var protectColorProfile: Bool
    public var protectHDR: Bool

    public init(enabled: Bool = false, protectMode: Bool = true, protectRotation: Bool = true, protectMainDisplay: Bool = true,
                protectArrangement: Bool = false, protectMirroring: Bool = false, protectColorProfile: Bool = true,
                protectHDR: Bool = false) {
        self.enabled = enabled
        self.protectMode = protectMode
        self.protectRotation = protectRotation
        self.protectMainDisplay = protectMainDisplay
        self.protectArrangement = protectArrangement
        self.protectMirroring = protectMirroring
        self.protectColorProfile = protectColorProfile
        self.protectHDR = protectHDR
    }
}

/// Per-display preferences (AppSettings.displays[key]).
public struct DisplaySettings: Codable, Equatable, Sendable {
    /// User-visible alias (nil = system name).
    public var alias: String?
    /// Hide this display from the menu bar popover.
    public var hiddenInMenu: Bool
    public var brightnessBackend: BrightnessBackendPreference
    public var ddcEnabled: Bool
    /// Raw DDC range actually used for 0...100% (some monitors misbehave near the extremes).
    public var ddcMinValue: Int?
    public var ddcMaxValue: Int?
    /// Last known values (restored on connect when BrightnessSettings.restoreOnLaunch).
    public var savedBrightness: Double?
    public var savedContrast: Double?
    public var savedVolume: Double?
    /// Allow XDR/HDR boost for this display.
    public var xdrAllowed: Bool
    public var colorAdjustment: ColorAdjustment
    /// DisplayMode.resolutionKey values pinned as favorites.
    public var favoriteResolutions: [String]
    /// Configuration protection targets (captured when the user changes them through Ekran).
    public var protectedMode: DisplayModeSpec?
    /// A risky resolution the user kept in the confirmation panel, checked once in the next login session
    /// (see KeptModeRecord). Owned by DisplayService.
    public var keptMode: KeptModeRecord?
    public var protectedRotation: Int?
    public var protectedHDR: Bool?
    public var colorProfilePath: String?
    public var hiDPIMirror: HiDPIMirrorConfig?
    /// Custom names for DDC input sources (raw value → name) and extra raw values to offer.
    public var inputSourceNames: [String: String]
    public var customInputSources: [UInt16]

    public init(alias: String? = nil, hiddenInMenu: Bool = false, brightnessBackend: BrightnessBackendPreference = .automatic,
                ddcEnabled: Bool = true, ddcMinValue: Int? = nil, ddcMaxValue: Int? = nil, savedBrightness: Double? = nil,
                savedContrast: Double? = nil, savedVolume: Double? = nil, xdrAllowed: Bool = true,
                colorAdjustment: ColorAdjustment = .identity, favoriteResolutions: [String] = [],
                protectedMode: DisplayModeSpec? = nil, protectedRotation: Int? = nil, protectedHDR: Bool? = nil,
                colorProfilePath: String? = nil, hiDPIMirror: HiDPIMirrorConfig? = nil,
                inputSourceNames: [String: String] = [:], customInputSources: [UInt16] = [],
                keptMode: KeptModeRecord? = nil) {
        self.keptMode = keptMode
        self.alias = alias
        self.hiddenInMenu = hiddenInMenu
        self.brightnessBackend = brightnessBackend
        self.ddcEnabled = ddcEnabled
        self.ddcMinValue = ddcMinValue
        self.ddcMaxValue = ddcMaxValue
        self.savedBrightness = savedBrightness
        self.savedContrast = savedContrast
        self.savedVolume = savedVolume
        self.xdrAllowed = xdrAllowed
        self.colorAdjustment = colorAdjustment
        self.favoriteResolutions = favoriteResolutions
        self.protectedMode = protectedMode
        self.protectedRotation = protectedRotation
        self.protectedHDR = protectedHDR
        self.colorProfilePath = colorProfilePath
        self.hiDPIMirror = hiDPIMirror
        self.inputSourceNames = inputSourceNames
        self.customInputSources = customInputSources
    }
}

/// A risky (hidden or not desktop-usable) resolution the user kept after trying it. Keep commits the already-current
/// mode with "permanently"; macOS may not save a permanent configuration that changes nothing, so in the next login
/// session (`session` != LoginSession.current) DisplayService checks once, when the display is first seen:
/// still `applied` → it was saved, forget the record; back at `previous` → switch to `applied` for real (saved) and
/// show the confirmation panel again, whose Revert/timeout switches back to `previous`; anything else → the user
/// changed it elsewhere, forget it. A later mode change through Ekran for that display also forgets it.
public struct KeptModeRecord: Codable, Equatable, Hashable, Sendable {
    public var applied: DisplayModeSpec
    public var previous: DisplayModeSpec?
    public var keptAt: Date
    /// LoginSession.current when the mode was kept.
    public var session: String

    public init(applied: DisplayModeSpec, previous: DisplayModeSpec?, keptAt: Date = Date(),
                session: String = LoginSession.current) {
        self.applied = applied
        self.previous = previous
        self.keptAt = keptAt
        self.session = session
    }
}

/// Settings window tabs (also used for deep links: ekran://settings?tab=displays).
public enum SettingsTab: String, CaseIterable, Identifiable, Codable, Sendable {
    case general, displays, brightness, virtualScreens, pip, keyboard, presets, advanced, about
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .general: return "General"
        case .displays: return "Displays"
        case .brightness: return "Brightness"
        case .virtualScreens: return "Virtual Screens"
        case .pip: return "Picture in Picture"
        case .keyboard: return "Keyboard"
        case .presets: return "Presets & Rules"
        case .advanced: return "Advanced"
        case .about: return "About"
        }
    }
    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .displays: return "display.2"
        case .brightness: return "sun.max"
        case .virtualScreens: return "rectangle.dashed"
        case .pip: return "pip"
        case .keyboard: return "keyboard"
        case .presets: return "square.stack.3d.up"
        case .advanced: return "wrench.and.screwdriver"
        case .about: return "info.circle"
        }
    }
}

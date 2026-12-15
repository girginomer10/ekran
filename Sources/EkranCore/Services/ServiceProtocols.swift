import Foundation
import CoreGraphics

// ============================================================================================
//  SERVICE CONTRACTS
//  Every feature module implements one (or two) of these protocols. UI modules only see these.
//
//  Rules for implementers:
//   • Do NOT touch other services in init(). Cross-service work starts in start() — the app calls
//     start() on every service only after all of them are registered in `Services`.
//   • Public methods may be called from the main thread (UI) — never block it for long. Hardware
//     I/O (DDC) runs on background queues; results are published to AppState on the main thread.
//   • Throwing methods throw EkranError / DDCError with a user-facing message.
//   • Do not mark conformers or requirements @MainActor (keeps the Swift 5 mode build simple);
//     dispatch to the main thread internally where AppKit requires it.
// ============================================================================================

public protocol EkranService: AnyObject {
    /// Called once at launch after every service is registered, in this order:
    /// display, ddc, virtualScreens, color, brightness, stream, osd, keyboard, automation.
    func start()
    /// Called at quit in reverse order. Restore anything that must not outlive the app.
    func stop()
}

// MARK: - Displays (EkranDisplays)

public protocol DisplayServicing: EkranService {
    /// Online displays (also mirrored into AppState.displays on the main thread).
    var displays: [DisplayInfo] { get }
    /// Re-enumerates displays, updates AppState and fires AppEvents.displaysChanged.
    /// Called automatically on CGDisplayRegisterReconfigurationCallback (debounced) and on wake.
    func refresh()
    func display(id: DisplayID) -> DisplayInfo?
    func display(key: DisplayKey) -> DisplayInfo?

    // Modes
    /// All modes of a display, sorted by width desc, height desc, HiDPI first, refresh desc.
    /// includeHidden adds modes only reachable through private APIs (DisplayMode.isHidden = true).
    func modes(for id: DisplayID, includeHidden: Bool) -> [DisplayMode]
    func currentMode(for id: DisplayID) -> DisplayMode?
    /// Switches mode (public API when possible, MonitorPanel/CGS for hidden modes). Fires userChangedConfiguration.
    /// RISKY modes (isHidden, or !isUsableForDesktopGUI) with `confirmation == .automatic` are applied TENTATIVELY:
    /// for the session only, published in AppState.pendingModeChanges, with the service's own floating
    /// "Keep this resolution?" panel (countdown, Keep / Revert; shown on another display when possible) and an
    /// automatic revert after ModeConfirmation.timeout (also at quit). Only safe or confirmed modes are saved
    /// permanently and recorded as DisplaySettings.protectedMode. `.never` applies permanently right away.
    /// Ekran's own virtual screens and HiDPI helpers are never tentative (they cannot lose their signal).
    /// While the service is starting or quitting a risky `.automatic` change throws (no confirmation is possible).
    /// (Use the two-argument convenience overloads below for the default `.automatic`.)
    func setMode(_ mode: DisplayMode, for id: DisplayID, confirmation: ModeConfirmation) throws
    func setMode(matching spec: DisplayModeSpec, for id: DisplayID, confirmation: ModeConfirmation) throws
    /// Keeps a tentatively applied mode (saves it permanently, records protectedMode). No-op if nothing is pending.
    func confirmPendingMode(for id: DisplayID)
    /// Reverts a tentatively applied mode now. No-op if nothing is pending.
    func revertPendingMode(for id: DisplayID)

    // Arrangement & mirroring
    func setMainDisplay(_ id: DisplayID) throws
    /// Moves displays (global CG coordinates, points). Displays not listed keep their origin.
    func setOrigins(_ origins: [DisplayID: CGPoint]) throws
    /// Makes `id` mirror `master`; master == nil stops mirroring for `id`.
    func mirror(_ id: DisplayID, of master: DisplayID?) throws
    func stopAllMirroring() throws

    // Rotation (0/90/180/270)
    func setRotation(_ degrees: Int, for id: DisplayID) throws

    // Soft connect / disconnect (CGSConfigureDisplayEnabled). Disconnected displays are persisted and published in
    // AppState.disconnectedDisplays. disconnect() enforces AppState.disconnectBlockReason(for:) (throws with that
    // text), routes Ekran's own virtual screens to VirtualScreenServicing.disconnect, and for a HiDPI-mirrored panel
    // first tears the helper down (keeping DisplaySettings.hiDPIMirror, so HiDPI comes back after reconnect).
    func disconnect(_ id: DisplayID) throws
    func reconnect(_ id: DisplayID) throws
    func reconnectAll()
    var disconnectedDisplays: [DisconnectedDisplay] { get }

    // HDR & reference presets
    func setHDR(_ enabled: Bool, for id: DisplayID) throws
    func presets(for id: DisplayID) -> [DisplayPresetInfo]
    func activatePreset(_ presetID: Int, for id: DisplayID) throws

    // Underscan (TVs/projectors)
    func underscanRange(for id: DisplayID) -> ClosedRange<Int>?
    func underscan(for id: DisplayID) -> Int?
    func setUnderscan(_ value: Int, for id: DisplayID) throws

    // Info
    func edid(for id: DisplayID) -> Data?
    func parsedEDID(for id: DisplayID) -> EDIDInfo?
    /// Rows for the "Display information" pane (name, vendor, product, serial, resolution, refresh, scale,
    /// physical size, diagonal, PPI, transport, HDR, rotation, UUID key, display ID, IO location…).
    func infoRows(for id: DisplayID) -> [InfoRow]
    /// Shows a large label (name + index) on every display for `duration` seconds.
    func identifyDisplays(duration: TimeInterval)

    // Sidecar (iPad). Also keeps AppState.sidecarDevices updated.
    func refreshSidecarDevices()
    func connectSidecar(_ deviceID: String, completion: @escaping (Error?) -> Void)
    func disconnectSidecar(_ deviceID: String, completion: @escaping (Error?) -> Void)
}

// MARK: - DDC/CI (EkranDDC)

public protocol DDCServicing: EkranService {
    /// Rebuilds the display ↔ I2C channel mapping. Done automatically on AppEvents.displaysChanged.
    func rescan()
    /// True if a DDC channel was matched to this display (it may still reject some codes).
    func isAvailable(for id: DisplayID) -> Bool
    /// Asynchronous read; completion is called on the MAIN thread.
    func read(_ code: VCPCode, for id: DisplayID, completion: @escaping (Result<VCPValue, DDCError>) -> Void)
    /// Asynchronous write. Rapid writes to the same (display, code) are coalesced — only the latest value is sent.
    /// completion (optional) is called on the MAIN thread.
    func write(_ code: VCPCode, value: UInt16, for id: DisplayID, completion: ((Result<Void, DDCError>) -> Void)?)
    /// Blocking variants — NEVER call on the main thread.
    func readSync(_ code: VCPCode, for id: DisplayID) -> Result<VCPValue, DDCError>
    func writeSync(_ code: VCPCode, value: UInt16, for id: DisplayID) -> Result<Void, DDCError>
    /// Reads brightness/contrast/volume/mute/input/power to discover supported controls (main-thread completion).
    func probe(_ id: DisplayID, completion: @escaping (DDCProbeResult) -> Void)
    /// VCP capabilities string (0xF3 request), e.g. "(prot(monitor)type(LCD)vcp(10 12 60(0F 11 12) 62…))".
    func capabilitiesString(for id: DisplayID, completion: @escaping (Result<String, DDCError>) -> Void)
    /// True once the first channel scan after launch has finished. Until then isAvailable(for:) is false even for
    /// monitors that support DDC, so brightness-backend decisions for external displays should wait for it.
    var hasCompletedInitialScan: Bool { get }
    /// When the most recent FINISHED channel scan started (nil before the first one finishes). Every scan, also one
    /// that leaves the channel map unchanged, updates it on the main thread and then asks BrightnessServicing to
    /// refreshAll(). A display that was already online when that scan started has had its chance: if
    /// isAvailable(for:) is still false, it has no usable DDC channel (until the next display change rescans).
    var lastCompletedScanStart: Date? { get }
}

// MARK: - Virtual screens (EkranVirtual)

public protocol VirtualScreenServicing: EkranService {
    /// CGVirtualDisplay is available on this system.
    var isSupported: Bool { get }
    /// Configs come from SettingsStore.settings.virtualScreens (the service observes it).
    @discardableResult func add(_ config: VirtualScreenConfig) -> VirtualScreenConfig
    /// Saves the config; reconnects the screen if it is connected and its modes changed.
    func update(_ config: VirtualScreenConfig)
    /// Disconnects (if needed) and deletes the config.
    func remove(_ configID: UUID)
    /// Creates the virtual display. Updates AppState.connectedVirtualScreens.
    @discardableResult func connect(_ configID: UUID) throws -> DisplayID
    func disconnect(_ configID: UUID)
    func toggle(_ configID: UUID)
    func isConnected(_ configID: UUID) -> Bool
    func displayID(for configID: UUID) -> DisplayID?
    func config(forDisplay id: DisplayID) -> VirtualScreenConfig?
    func isOwnVirtualDisplay(_ id: DisplayID) -> Bool
    /// The point resolutions `connect` creates for `config` (the same algorithm), for editor previews.
    func plannedResolutions(for config: VirtualScreenConfig) -> [ResolutionSize]

    /// HiDPI on any display: creates a helper virtual screen with 2x modes matching the physical display's
    /// aspect ratio, makes the physical display mirror it, and selects the requested "looks like" mode
    /// (config nil = native resolution). Persists DisplaySettings.hiDPIMirror and updates AppState.hiDPIMirrors.
    func enableHiDPIMirror(for physical: DisplayID, config: HiDPIMirrorConfig?) throws
    func disableHiDPIMirror(for physical: DisplayID)
    func hiDPIMirrorHelper(for physical: DisplayID) -> DisplayID?
}

// MARK: - Color, software dimming, XDR, profiles (EkranColor)

public protocol ColorServicing: EkranService {
    /// User color adjustments (persisted in DisplaySettings.colorAdjustment by the caller or the service).
    func adjustment(for id: DisplayID) -> ColorAdjustment
    func setAdjustment(_ adjustment: ColorAdjustment, for id: DisplayID)
    /// Software dimming factor 0...1 (1 = none). Uses BrightnessSettings.softwareDimmingMethod
    /// (gamma table; falls back to an overlay where gamma is unsupported, e.g. virtual/AirPlay/Sidecar).
    func setSoftwareBrightness(_ value: Double, for id: DisplayID)
    func softwareBrightness(for id: DisplayID) -> Double
    func supportsGamma(_ id: DisplayID) -> Bool
    /// Re-applies all gamma tables/overlays (after wake, reconfiguration, ColorSync resets).
    func reapplyAll()
    /// CGDisplayRestoreColorSyncSettings + remove overlays.
    func restoreSystemColors()

    /// XDR / HDR brightness upscaling. maxXDRBoost = min(EDR headroom, BrightnessSettings.xdrMaxBoost); 1 = unsupported.
    func maxXDRBoost(for id: DisplayID) -> Double
    /// factor 1 = off. Uses BrightnessSettings.xdrMethod.
    func setXDRBoost(_ factor: Double, for id: DisplayID)
    func xdrBoost(for id: DisplayID) -> Double

    /// Full black overlay ("turn off" a display without disconnecting it). Updates AppState.blackedOut.
    func setBlackout(_ enabled: Bool, for id: DisplayID)
    func isBlackedOut(_ id: DisplayID) -> Bool
    /// Why blacking out `id` is refused right now (it would leave no visible display, or would hide the only menu
    /// bar while "Displays have separate Spaces" is off); nil = allowed. Turning a blackout off is always allowed.
    func blackoutBlockReason(for id: DisplayID) -> String?

    /// ICC profiles installed in /System/Library/ColorSync/Profiles, /Library/ColorSync/Profiles, ~/Library/ColorSync/Profiles.
    func availableProfiles() -> [ColorProfileInfo]
    func currentProfile(for id: DisplayID) -> ColorProfileInfo?
    /// nil restores the factory profile. Persists DisplaySettings.colorProfilePath.
    func setProfile(_ profile: ColorProfileInfo?, for id: DisplayID) throws
}

// MARK: - Brightness coordination (EkranBrightness)

public protocol BrightnessServicing: EkranService {
    /// Re-detects the backend (native / DDC / software) and re-reads values. Updates AppState.controls[id].
    func refresh(_ id: DisplayID)
    func refreshAll()
    func backend(for id: DisplayID) -> BrightnessBackend
    /// True when brightness requests for `id` are honored: it has a backend, or its backend is still being discovered
    /// (DisplayControlState.isPending; the latest request is kept and applied once the backend is known, and it
    /// supersedes the saved level that would otherwise be restored). Callers that decide whether to offer or apply
    /// brightness use this, never `backend(for:) != .none`.
    func canControlBrightness(for id: DisplayID) -> Bool
    /// Re-reads the native (DisplayServices) brightness of `id` and publishes it, without re-resolving the backend
    /// or probing DDC. Cheap; a no-op for displays whose backend is not native. Use it after macOS itself handled a
    /// brightness key, instead of refresh(_:).
    func rereadNativeLevel(for id: DisplayID)

    /// Unified level: 0...1 = brightness (combined hardware+software), 1...2 = XDR boost range
    /// (only when the display supports it and BrightnessSettings.xdrInUnifiedRange).
    func level(for id: DisplayID) -> Double
    func setLevel(_ level: Double, for id: DisplayID, animated: Bool)
    /// Combined brightness 0...1 (no XDR).
    func brightness(for id: DisplayID) -> Double
    func setBrightness(_ value: Double, for id: DisplayID, animated: Bool)
    /// One keyboard step (direction +1/-1). fine = 1/64 steps. Continues into XDR when allowed. Returns the new unified level.
    @discardableResult func step(_ direction: Int, fine: Bool, for id: DisplayID) -> Double
    /// XDR boost factor directly (1 = off).
    func setXDRBoost(_ factor: Double, for id: DisplayID)

    // DDC extras (no-ops when unsupported)
    func setContrast(_ value: Double, for id: DisplayID)
    func setVolume(_ value: Double, for id: DisplayID)
    func setMuted(_ muted: Bool, for id: DisplayID)
    /// Returns the new volume, nil if unsupported.
    @discardableResult func stepVolume(_ direction: Int, fine: Bool, for id: DisplayID) -> Double?
    func setInputSource(_ value: UInt16, for id: DisplayID)
    func setPowerMode(_ mode: DDCPowerMode, for id: DisplayID)
}

// MARK: - Picture in Picture & streaming (EkranStream)

/// Display sources are canonicalized: a mirrored panel (incl. a HiDPI-mirrored one) is captured through its mirror
/// master / helper (AppState.captureSource(for:)); sessions publish that canonical ID as sourceDisplayID.
public protocol StreamServicing: EkranService {
    var hasScreenCapturePermission: Bool { get }
    /// Prompts for Screen Recording permission (CGRequestScreenCaptureAccess) / opens System Settings.
    func requestScreenCapturePermission()
    /// Opens a floating PIP window showing `source`. Returns the session ID (nil on failure; error reported to AppState).
    @discardableResult func startPIP(source: DisplayID, options: PIPOptions?) -> UUID?
    /// Covers `target` with a full-screen live stream of `source` ("teleport"/streaming).
    @discardableResult func startStream(source: DisplayID, target: DisplayID, options: PIPOptions?) -> UUID?
    func stop(_ sessionID: UUID)
    func stopAll()
    /// Stops the live display PIP of `source` (starting, running or restarting; see StreamSessionInfo.isLive) or, if
    /// there is none, starts one with the default options. Returns what it did, so callers report the real outcome.
    @discardableResult func togglePIP(source: DisplayID) -> PIPToggleOutcome
    func updateOptions(_ options: PIPOptions, for sessionID: UUID)
    /// On-screen windows that can be captured (Ekran's own windows excluded), front to back; completion on main.
    func listCapturableWindows(completion: @escaping ([CapturableWindowInfo]) -> Void)
    /// Floating PIP of a single window (keeps following the window across displays and Spaces).
    @discardableResult func startWindowPIP(windowID: UInt32, options: PIPOptions?) -> UUID?
    /// Lets the user pick a window with the system content picker (SCContentSharingPicker) and opens a PIP of it.
    func pickWindowForPIP(options: PIPOptions?)
}

// MARK: - Keyboard & OSD (EkranInput)

public protocol KeyboardServicing: EkranService {
    var isAccessibilityTrusted: Bool { get }
    /// Shows the system Accessibility prompt.
    func requestAccessibility()
    /// Re-registers global hotkeys from SettingsStore.settings.hotkeys (also done automatically on change).
    func reloadHotkeys()
    /// While true, global hotkeys are suspended (used by the shortcut recorder UI).
    var isRecordingShortcut: Bool { get set }
}

public protocol OSDServicing: EkranService {
    /// value 0...1 (for .xdr: 0...1 of the boost range). Respects OSDSettings (style/position/duration).
    func show(_ kind: OSDKind, value: Double, on id: DisplayID)
    func showText(_ text: String, symbol: String?, on id: DisplayID)
}

// MARK: - Automation: presets, protection, rules, commands, login item, overrides (EkranAutomation)

public protocol AutomationServicing: EkranService {
    // Presets (stored in SettingsStore.settings.presets)
    @discardableResult func saveCurrentConfiguration(name: String) -> ConfigurationPreset
    func applyPreset(_ presetID: UUID)
    func deletePreset(_ presetID: UUID)

    /// Executes a hotkey/menu action.
    func perform(_ action: HotkeyAction)

    /// CLI / URL scheme / distributed-notification commands (see `ekran help` for the full grammar).
    /// Asynchronous: commands that wait for hardware or the system (Sidecar, DDC reads/writes and capabilities…)
    /// return to the run loop while they wait, so the app keeps handling events, hotkeys and its own panels.
    /// `completion` is called exactly once, on the main thread, never synchronously inside this call; callers that
    /// serialize commands (the CLI bridge) must wait for it before starting the next one. Call on the main thread.
    func execute(_ request: CommandRequest, completion: @escaping (CommandResponse) -> Void)
    /// ekran:// links. Read-only and UI verbs run directly; anything that changes state asks for confirmation first
    /// unless GeneralSettings.allowURLCommandsWithoutConfirmation (any web page or app can open a URL).
    func handle(url: URL)

    // Login item (SMAppService)
    var launchAtLoginEnabled: Bool { get }
    func setLaunchAtLogin(_ enabled: Bool) throws

    // System display overrides (/Library/Displays/Contents/Resources/Overrides, admin prompt)
    // The administrator prompt never blocks the main thread: completions arrive on MAIN; nil = success; an error with
    // EkranError.isCancellation == true means the user dismissed the password prompt (show nothing).
    func overrideStatus(for id: DisplayID) -> OverrideStatus
    func installOverride(for id: DisplayID, options: OverrideOptions, completion: @escaping (Error?) -> Void)
    func removeOverride(for id: DisplayID, completion: @escaping (Error?) -> Void)

    /// Symlinks the app binary to /usr/local/bin/ekran (admin prompt).
    func installCommandLineTool(completion: @escaping (Error?) -> Void)
    var commandLineToolInstalled: Bool { get }
}

// MARK: - UI routing (implemented by the app target)

public protocol UIRouting: AnyObject {
    func openSettings(tab: SettingsTab?, display: DisplayKey?)
    func showMenu()
    func closeMenu()
    func quit()
}

// MARK: - Convenience

public extension DisplayServicing {
    /// setMode with the default `.automatic` confirmation (risky modes are tentative, see the requirement).
    func setMode(_ mode: DisplayMode, for id: DisplayID) throws {
        try setMode(mode, for: id, confirmation: .automatic)
    }

    func setMode(matching spec: DisplayModeSpec, for id: DisplayID) throws {
        try setMode(matching: spec, for: id, confirmation: .automatic)
    }
}

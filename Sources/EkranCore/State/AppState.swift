import Foundation
import Combine

/// Single source of truth for the UI. Services WRITE their part (on the main thread — use `mutate`);
/// UI modules READ it via @ObservedObject / @EnvironmentObject and send commands through `Services`.
///
/// Ownership (who writes what):
///   displays, disconnectedDisplays, sidecarDevices ........ DisplayServicing
///   pendingModeChanges ...................................... DisplayServicing (tentative risky modes)
///   controls ................................................ BrightnessServicing
///   connectedVirtualScreens, hiDPIMirrors, pendingHiDPISetups  VirtualScreenServicing
///   blackedOut .............................................. ColorServicing
///   streamSessions, permissions.screenRecording ............. StreamServicing
///   permissions.accessibility ............................... KeyboardServicing
///   settingsTab, settingsDisplay ............................ UI (navigation)
///   toast ................................................... anyone, via report(_:)/notify(_:)
public final class AppState: ObservableObject {
    public static let shared = AppState()

    @Published public var displays: [DisplayInfo] = []
    @Published public var disconnectedDisplays: [DisconnectedDisplay] = []
    @Published public var sidecarDevices: [SidecarDeviceInfo] = []
    @Published public var controls: [DisplayID: DisplayControlState] = [:]
    /// VirtualScreenConfig.id → display ID of the connected virtual screen.
    @Published public var connectedVirtualScreens: [UUID: DisplayID] = [:]
    /// Physical display ID → helper virtual display ID while HiDPI mirroring is active (or being set up).
    @Published public var hiDPIMirrors: [DisplayID: DisplayID] = [:]
    /// Physical displays whose HiDPI helper is being set up or rebuilt (pending helpers and deferred rebuilds).
    @Published public var pendingHiDPISetups: Set<DisplayID> = []
    @Published public var blackedOut: Set<DisplayID> = []
    @Published public var streamSessions: [StreamSessionInfo] = []
    @Published public var permissions = PermissionState()
    @Published public var settingsTab: SettingsTab = .general
    @Published public var settingsDisplay: DisplayKey?
    @Published public var toast: ToastMessage?
    /// Risky mode changes waiting for "Keep / Revert" (display ID → pending change). See ModeConfirmation.
    @Published public var pendingModeChanges: [DisplayID: PendingModeChange] = [:]
    /// Display keys with an unconfirmed risky mode record on disk (kept in step with `unconfirmed-modes.json`).
    @Published public var unconfirmedModeKeys: Set<DisplayKey> = []

    public init() {}

    // MARK: Mutation

    /// Applies `block` on the main thread (immediately if already there).
    public func mutate(_ block: @escaping (AppState) -> Void) {
        MainThread.run { block(self) }
    }

    // MARK: Queries

    public func display(_ id: DisplayID) -> DisplayInfo? { displays.first { $0.id == id } }
    public func display(key: DisplayKey) -> DisplayInfo? { displays.first { $0.key == key } }

    /// Alias (if set) or system name.
    public func displayName(_ id: DisplayID) -> String {
        guard let info = display(id) else { return "Display \(id)" }
        return displayName(info)
    }

    public func displayName(_ info: DisplayInfo) -> String {
        if let alias = SettingsStore.shared.settings.displays[info.key]?.alias, !alias.isEmpty { return alias }
        return info.name
    }

    public func control(_ id: DisplayID) -> DisplayControlState { controls[id] ?? DisplayControlState() }

    /// Helper virtual displays used for HiDPI mirroring.
    public var hiDPIHelperIDs: Set<DisplayID> { Set(hiDPIMirrors.values) }

    /// Displays to show in UI lists: excludes HiDPI helper virtual screens. (Callers that build the menu also
    /// honor `DisplaySettings.hiddenInMenu`; settings lists show every display.)
    public var visibleDisplays: [DisplayInfo] {
        let helpers = hiDPIHelperIDs
        return displays.filter { !helpers.contains($0.id) }
    }

    /// The display whose modes should be listed/changed for `id` (the HiDPI helper when mirroring is active).
    /// Also the display to capture for Picture in Picture / streaming (a mirrored panel cannot be captured).
    public func modeTarget(for id: DisplayID) -> DisplayID { hiDPIMirrors[id] ?? id }

    /// Inverse of `modeTarget(for:)`: maps a HiDPI helper virtual display to the physical display it serves
    /// (identity for every other display). Brightness, DDC, gamma, OSD placement and per-display settings always
    /// address the physical display; geometry lookups (display under the mouse, main display) may return the helper.
    public func physicalDisplay(for id: DisplayID) -> DisplayID {
        hiDPIMirrors.first(where: { $0.value == id })?.key ?? id
    }

    /// True when `info` is adjusted on its own: not a mirror, or a physical display mirroring its own HiDPI helper.
    public func isIndependent(_ info: DisplayInfo) -> Bool {
        guard let master = info.mirrorMaster else { return true }
        return hiDPIMirrors[info.id] == master
    }

    /// The live display session (PIP or stream; starting, running or restarting) whose capture source is `id` or, for
    /// a mirrored panel, its master (sessions record the canonical capture source; window sessions are ignored).
    public func session(forSource id: DisplayID) -> StreamSessionInfo? {
        let capture = captureSource(for: id)
        return streamSessions.first { $0.sourceWindowID == nil && $0.sourceDisplayID == capture && $0.isLive }
    }

    /// The display ScreenCaptureKit can capture for `id`: a mirrored panel (incl. a HiDPI-mirrored one) maps to its
    /// mirror master / helper. Same rule StreamService applies to every source it is given.
    public func captureSource(for id: DisplayID) -> DisplayID {
        if let helper = hiDPIMirrors[id] { return helper }
        return display(id)?.mirrorMaster ?? id
    }

    /// Main display, including a physical display whose HiDPI helper currently holds the main role.
    public func isEffectivelyMain(_ info: DisplayInfo) -> Bool {
        if info.isMain { return true }
        guard let helper = hiDPIMirrors[info.id] else { return false }
        return display(helper)?.isMain ?? false
    }

    /// The display that owns the arrangement position / main role for `id` (the HiDPI helper when active).
    public func arrangementTarget(for id: DisplayID) -> DisplayID { hiDPIMirrors[id] ?? id }

    /// True for Ekran's own virtual screens (not HiDPI helpers).
    public func isOwnVirtualScreen(_ id: DisplayID) -> Bool {
        if hiDPIHelperIDs.contains(id) { return false }
        return connectedVirtualScreens.values.contains(id) || (display(id)?.isOwnVirtual ?? false)
    }

    // MARK: Usable displays (ONE rule each; used by panel placement, the disconnect guard and its safety net)

    /// A real screen: built-in, external, Sidecar or AirPlay. Not a HiDPI helper, not one of Ekran's virtual screens,
    /// not a third-party virtual or unknown display (dummies and other apps' virtual screens may be invisible).
    private func isRealScreen(_ info: DisplayInfo) -> Bool {
        if hiDPIHelperIDs.contains(info.id) || isOwnVirtualScreen(info.id) || info.isOwnVirtual { return false }
        return info.kind != .virtual && info.kind != .unknown
    }

    /// The master of `info`'s hardware mirror set, or `info.id` itself when it is not mirroring another display.
    private func mirrorSetRoot(of info: DisplayInfo) -> DisplayID {
        info.mirrorMaster ?? info.id
    }

    /// True when any member of the mirror set rooted at `root` is blacked out. Matches where `OverlayController` puts
    /// its blackout window (`ScreenLookup.screen(for:)`): blacking out a master, HiDPI helper or any mirror slave covers
    /// the mirror set's shared screen for every member.
    private func isMirrorSetBlackedOut(root: DisplayID) -> Bool {
        blackedOut.contains(root) || displays.contains { $0.mirrorMaster == root && blackedOut.contains($0.id) }
    }

    /// True when `info` is awake and either active itself or mirroring an active, awake master (a HiDPI helper, a
    /// virtual screen, or another real display).
    private func isDrivenAndAwake(_ info: DisplayInfo) -> Bool {
        guard !info.isAsleep else { return false }
        if let masterID = info.mirrorMaster {
            guard let master = display(masterID) else { return false }
            return master.isActive && !master.isAsleep
        }
        return info.isActive
    }

    /// A display that shows a picture right now: driven and awake, with no blackout covering its mirror set.
    private func isLit(_ info: DisplayInfo) -> Bool {
        isDrivenAndAwake(info) && !isMirrorSetBlackedOut(root: mirrorSetRoot(of: info))
    }

    /// Real, lit displays that currently show the picture of `id`'s screen (the mirror set containing `id`). An
    /// unmirrored HiDPI helper or virtual screen yields `[]`; a mirrored helper or virtual master yields every lit real
    /// display actually mirroring it; a real screen (Sidecar and AirPlay count: they show a picture now) yields itself
    /// and any lit real mirrors; a blackout on any member of the mirror set yields `[]`. Callers that must exclude
    /// specific displays (such as a display with an unconfirmed mode change) filter this list instead of only testing
    /// `canShowUI(on:)`.
    public func uiViewers(for id: DisplayID) -> [DisplayID] {
        guard let info = display(id) else { return [] }
        let root = mirrorSetRoot(of: info)
        return displays.filter { mirrorSetRoot(of: $0) == root && isRealScreen($0) && isLit($0) }.map(\.id)
    }

    /// True when the user can see Ekran UI placed on the screen of `id` right now (confirmation panels, prompts).
    public func canShowUI(on id: DisplayID) -> Bool {
        !uiViewers(for: id).isEmpty
    }

    /// A lit wired display (built-in or external) that cannot vanish on its own the way an iPad (Sidecar) or an AirPlay
    /// receiver can. A HiDPI helper counts only while its wired physical panel is actually mirroring it. The disconnect
    /// guard needs one of these to remain.
    public func isDependableDisplay(_ id: DisplayID) -> Bool {
        let physical = physicalDisplay(for: id)
        guard id == physical || display(physical)?.mirrorMaster == id else { return false }
        guard let info = display(physical), info.kind == .builtIn || info.kind == .external, isRealScreen(info) else {
            return false
        }
        return isLit(info)
    }

    /// True when `infos` (an online display list, e.g. the one DisplayService just built, or `displays`) still holds
    /// a built-in or external display other than `excluded` (HiDPI helpers and Ekran's own virtual screens never
    /// count) that is not switched off in software: active, asleep, mirrored or mirroring a HiDPI helper. Sleeping
    /// displays still count, so display sleep is never "no display left", while a wired display disabled in software
    /// by another app does not keep the disconnect safety net from rescuing Ekran's own disconnected displays.
    public func hasWiredDisplay(among infos: [DisplayInfo], excluding excluded: Set<DisplayID> = []) -> Bool {
        infos.contains { info in
            guard info.kind == .builtIn || info.kind == .external, !excluded.contains(info.id) else { return false }
            guard isRealScreen(info) else { return false }
            return info.isActive || info.isAsleep || info.mirrorMaster != nil || hiDPIMirrors[info.id] != nil
        }
    }

    /// Why `id` cannot be soft-disconnected right now; nil = allowed. ONE rule for the menu, Settings, automation and
    /// DisplayService. Ekran's own virtual screens are always allowed (they are disconnected through
    /// VirtualScreenServicing.disconnect, not CGS). For anything else at least one OTHER dependable display must stay:
    /// wired (built-in or external), driven and awake, not blacked out and not mirroring `id` or its HiDPI helper
    /// (isDependableDisplay). Sidecar and AirPlay displays do not count: they can disappear at any moment and take the
    /// last picture along.
    public func disconnectBlockReason(for id: DisplayID) -> String? {
        if isOwnVirtualScreen(id) { return nil }
        if let physical = hiDPIMirrors.first(where: { $0.value == id })?.key {
            return "This is the HiDPI helper of \(displayName(physical)). Turn HiDPI off instead."
        }
        let helpers = hiDPIHelperIDs
        let targetHelper = hiDPIMirrors[id]
        let mirrorsTarget: (DisplayInfo) -> Bool = {
            $0.mirrorMaster == id || (targetHelper != nil && $0.mirrorMaster == targetHelper)
        }
        let others = displays.filter { $0.id != id && !helpers.contains($0.id) }
        if others.contains(where: { !mirrorsTarget($0) && isDependableDisplay($0.id) }) { return nil }
        // Check blacked-out wired displays first: turning blackout off on one would make the disconnect allowed,
        // even when a wireless or virtual display is also connected.
        if others.contains(where: {
            ($0.kind == .builtIn || $0.kind == .external) && !mirrorsTarget($0) && isRealScreen($0)
                && isDrivenAndAwake($0) && isMirrorSetBlackedOut(root: mirrorSetRoot(of: $0))
        }) {
            return "The other display is blacked out. Turn blackout off first."
        }
        if others.contains(where: { $0.kind == .sidecar || $0.kind == .airPlay }) {
            return "Only wireless or virtual displays would remain. Ekran keeps at least one wired display connected."
        }
        if others.contains(where: { $0.kind == .virtual || $0.kind == .unknown || isOwnVirtualScreen($0.id) }) {
            return "Only virtual displays would remain. Ekran keeps at least one real display connected."
        }
        return "Ekran keeps at least one display connected."
    }

    // MARK: Messages

    /// Shows an error toast in the UI and logs it.
    public func report(_ error: Error, context: String) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        Log.error("app", "\(context): \(message)")
        mutate { $0.toast = ToastMessage(text: "\(context): \(message)", isError: true) }
    }

    /// Shows an informational toast.
    public func notify(_ text: String) {
        mutate { $0.toast = ToastMessage(text: text, isError: false) }
    }
}

public struct PermissionState: Hashable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public init(accessibility: Bool = false, screenRecording: Bool = false) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
    }
}

public struct ToastMessage: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public var text: String
    public var isError: Bool
    public var date = Date()
    public init(text: String, isError: Bool) {
        self.text = text
        self.isError = isError
    }
}

/// App-wide events (Combine). Subjects are fired on the MAIN thread.
public final class AppEvents {
    public static let shared = AppEvents()
    private init() {}

    /// DisplayServicing finished a refresh that added/removed displays (also fired for mode/arrangement changes with empty diffs).
    public let displaysChanged = PassthroughSubject<DisplayChange, Never>()
    /// A display reconfiguration is about to happen (kCGDisplayBeginConfigurationFlag).
    public let displaysWillReconfigure = PassthroughSubject<Void, Never>()
    /// System woke from sleep (NSWorkspace.didWakeNotification) — fired by DisplayServicing.
    public let systemDidWake = PassthroughSubject<Void, Never>()
    /// Displays woke (NSWorkspace.screensDidWakeNotification) — fired by DisplayServicing.
    public let screensDidWake = PassthroughSubject<Void, Never>()
    /// The built-in display brightness changed (0...1) — fired by BrightnessServicing (used for sync).
    public let builtInBrightnessChanged = PassthroughSubject<Double, Never>()
    /// Display configuration changed through Ekran (layout, confirmed property, or settle-only mode/HDR change).
    public let userChangedConfiguration = PassthroughSubject<ConfigurationChange, Never>()
}

/// Kind of display configuration change reported on `AppEvents.userChangedConfiguration`.
public enum ConfigurationChangeKind: Equatable, Sendable {
    /// Deliberate layout change (main display, arrangement, mirroring): becomes the protected layout.
    case layout
    /// Confirmed per-display property change (permanent mode, Keep, rotation): captures settled origins
    /// once no enforcement is outstanding.
    case property
    /// Session-only or non-layout change (tentative mode switch, revert, recovery, kept-mode re-apply, HDR):
    /// opens a settle window so its own display events are ignored without capturing or cancelling enforcement.
    case settleOnly
}

/// Payload of `AppEvents.userChangedConfiguration`.
public struct ConfigurationChange: Equatable, Sendable {
    public let id: DisplayID
    public let kind: ConfigurationChangeKind

    public init(id: DisplayID, kind: ConfigurationChangeKind) {
        self.id = id
        self.kind = kind
    }
}

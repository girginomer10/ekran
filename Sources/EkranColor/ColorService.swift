import AppKit
import Combine
import ColorSync
import CoreGraphics
import EkranCore
import EkranPrivate

/// Color adjustments and software dimming through gamma tables, dimming / blackout overlays,
/// XDR / HDR brightness upscaling (EDR) and ICC display profiles.
///
/// Threading: public methods may be called from any thread. Requested values live in a locked store so
/// getters answer immediately; windows, AppState and SettingsStore are touched on the main thread only,
/// and gamma tables are composed and written on GammaController's private serial queue.
public final class ColorService: ColorServicing {
    /// Values readable from any thread.
    private struct SharedState {
        var softwareLevels: [DisplayID: Double] = [:]
        var xdrFactors: [DisplayID: Double] = [:]
        var blackouts: Set<DisplayID> = []
        var headroom: [DisplayID: Double] = [:]
        var kinds: [DisplayID: DisplayKind] = [:]
        var keys: [DisplayID: DisplayKey] = [:]
        var settings = ColorSettingsSnapshot()
    }

    /// Identity of an online display as last seen.
    private struct KnownDisplay: Equatable {
        var key: DisplayKey
        /// Vendor / model / serial — detects a display ID that was reused by a different display.
        var fingerprint: [UInt32]

        static func current(_ id: DisplayID, previous: KnownDisplay?) -> KnownDisplay {
            let fingerprint = [CGDisplayVendorNumber(id), CGDisplayModelNumber(id), CGDisplaySerialNumber(id)]
            var key = DisplayKey.make(for: id)
            // DisplayKey falls back to "v…-p…-s…" when ColorSync has no UUID for the display (it can happen
            // mid-reconfiguration): keep the stable UUID key already known for the same display.
            if key.rawValue.hasPrefix("v"), let previous, previous.fingerprint == fingerprint, !previous.key.rawValue.hasPrefix("v") {
                key = previous.key
            }
            return KnownDisplay(key: key, fingerprint: fingerprint)
        }
    }

    private let shared = LockedBox(SharedState())
    private let gamma = GammaController()
    private let catalog = ColorProfileCatalog()

    // Main-thread state.
    private var overlays: OverlayController?
    private var xdr: XDRController?
    private var started = false
    private var knownDisplays: [DisplayID: KnownDisplay] = [:]
    private var lastSettings: AppSettings?
    /// Keys whose persisted adjustments are not applied after restoreSystemColors() (until edited again).
    private var suspendedAdjustments: Set<DisplayKey> = []
    private var loggedUnsupported: Set<DisplayID> = []
    private var cancellables = Set<AnyCancellable>()
    private var colorSyncRelay: DistributedNotificationRelay?
    private var pendingReapplies: [(deadline: Date, item: DispatchWorkItem)] = []
    private var lastRecapture: Date = .distantPast
    private let screenChangeDebouncer = Debouncer(delay: 0.25)
    private let recaptureDebouncer = Debouncer(delay: 0.5)
    /// Safety-net timer (common run-loop modes) that lifts a blackout covering the only menu bar (see enforceBlackoutSafety).
    private var menuBarGuardTimer: Timer?
    /// Monotonic uptime when the pending menu-bar guard was first scheduled, capping total postponement.
    private var menuBarGuardSince: TimeInterval?
    /// Monotonic uptime when the currently scheduled menu-bar guard timer is due to fire.
    private var menuBarGuardFireUptime: TimeInterval?

    /// Grace period before a blackout covering the only menu bar is lifted (transient reconfigurations settle first)...
    private static let menuBarGuardDelay: TimeInterval = 1.5
    /// ...but repeated reconcile passes postpone the lift for at most this long.
    private static let menuBarGuardMaximumWait: TimeInterval = 5

    public init() {
        // SettingsStore is core state, not a service: reading it here keeps getters correct before start().
        let settings = SettingsStore.shared.settings
        shared.write { $0.settings = ColorSettingsSnapshot(settings) }
    }

    // MARK: - Lifecycle

    public func start() {
        onMain { [self] in startOnMain() }
    }

    public func stop() {
        MainThread.sync {
            MainActor.assumeIsolated { self.stopOnMain() }
        }
    }

    @MainActor private func startOnMain() {
        guard !started else { return }
        started = true
        let settings = SettingsStore.shared.settings
        lastSettings = settings
        shared.write { $0.settings = ColorSettingsSnapshot(settings) }

        let ids = DisplayList.online()
        knownDisplays = Dictionary(uniqueKeysWithValues: ids.map { ($0, KnownDisplay.current($0, previous: nil)) })
        refreshDisplayCaches(ids)
        gamma.start(displays: ids)
        for id in ids { updateGamma(for: id) }
        observe()
        catalog.prewarm()
        Log.info(colorLog, "Color service started with \(ids.count) display(s)")
    }

    @MainActor private func stopOnMain() {
        guard started else { return }
        started = false
        unobserve()
        gamma.stop()
        if shared.read({ $0.settings.restoreColorsOnQuit }) {
            // The process is about to exit: the restore has to have happened when stop() returns.
            restoreSystemColorsNow(waitForTables: true)
        } else {
            // Keep the user's tables, but nothing that depends on Ekran's windows (the XDR gamma gain only
            // works while the EDR trigger window exists).
            shared.write { state in
                state.xdrFactors.removeAll()
                state.blackouts.removeAll()
            }
            for id in knownDisplays.keys { updateGamma(for: id) }
            gamma.waitUntilIdle()
            overlays?.removeAll()
            xdr?.removeAll()
            publishBlackouts()
        }
        Log.info(colorLog, "Color service stopped")
    }

    // MARK: - Color adjustments

    public func adjustment(for id: DisplayID) -> ColorAdjustment {
        let key = displayKey(for: id)
        return shared.read { $0.settings.adjustment(for: key) }
    }

    public func setAdjustment(_ adjustment: ColorAdjustment, for id: DisplayID) {
        let value = adjustment.sanitized
        let key = displayKey(for: id)
        shared.write { $0.settings.adjustments[key] = value }
        onMain { [self] in
            suspendedAdjustments.remove(key)
            SettingsStore.shared.updateDisplay(key) { $0.colorAdjustment = value }
            updateGamma(for: id)
        }
    }

    public func supportsGamma(_ id: DisplayID) -> Bool {
        switch kind(of: id) {
        case .virtual, .airPlay, .sidecar:
            return false
        case .builtIn, .external, .unknown:
            return gamma.supportsGamma(id)
        }
    }

    public func reapplyAll() {
        onMain { [self] in reapplyEverything(reason: "requested") }
    }

    public func restoreSystemColors() {
        onMain { [self] in restoreSystemColorsNow(waitForTables: false) }
    }

    // MARK: - Software dimming

    public func setSoftwareBrightness(_ value: Double, for id: DisplayID) {
        let level = value.isFinite ? value.clamped(to: 0...1) : 1
        shared.write { $0.softwareLevels[id] = level >= 0.9995 ? nil : level }
        onMain { [self] in renderDimming(for: id) }
    }

    public func softwareBrightness(for id: DisplayID) -> Double {
        shared.read { $0.softwareLevels[id] } ?? 1
    }

    // MARK: - XDR / HDR upscaling

    public func maxXDRBoost(for id: DisplayID) -> Double {
        let key = displayKey(for: id)
        let (allowed, limit) = shared.read { ($0.settings.xdrAllowed(for: key), $0.settings.effectiveXDRMaxBoost) }
        guard allowed else { return 1 }
        let headroom = potentialHeadroom(for: id)
        guard headroom > 1.05 else { return 1 }
        return max(1, min(headroom, limit))
    }

    public func setXDRBoost(_ factor: Double, for id: DisplayID) {
        let requested = factor.isFinite ? factor : 1
        let cached = clampXDR(requested, for: id)
        shared.write { $0.xdrFactors[id] = cached > 1.001 ? cached : nil }
        onMain { [self] in
            // Re-clamp against the live EDR headroom (off the main thread only a cached value is available).
            let live = clampXDR(requested, for: id)
            if requested > 1.001 && live <= 1.001 {
                Log.info(colorLog, "Display \(id): XDR boost unavailable (no EDR headroom, or XDR disabled for this display)")
            }
            shared.write { $0.xdrFactors[id] = live > 1.001 ? live : nil }
            renderXDR(for: id)
        }
    }

    public func xdrBoost(for id: DisplayID) -> Double {
        shared.read { $0.xdrFactors[id] } ?? 1
    }

    // MARK: - Blackout

    /// Runs synchronously on the main thread (so isBlackedOut(_:) reflects the outcome right after the call there).
    /// Refuses — with an error toast — whatever blackoutBlockReason(for:) refuses.
    public func setBlackout(_ enabled: Bool, for id: DisplayID) {
        onMain { [self] in applyBlackout(enabled, for: id) }
    }

    public func isBlackedOut(_ id: DisplayID) -> Bool {
        shared.read { $0.blackouts.contains(id) }
    }

    public func blackoutBlockReason(for id: DisplayID) -> String? {
        // Screens and AppState are main-thread state; other threads wait briefly for the answer.
        MainThread.sync {
            MainActor.assumeIsolated { blackoutRefusal(for: id) }
        }
    }

    // MARK: - Color profiles

    public func availableProfiles() -> [ColorProfileInfo] {
        catalog.profiles()
    }

    public func currentProfile(for id: DisplayID) -> ColorProfileInfo? {
        catalog.currentProfile(for: id)
    }

    public func setProfile(_ profile: ColorProfileInfo?, for id: DisplayID) throws {
        let url = profile.map { URL(fileURLWithPath: $0.path) }
        try ColorSyncDisplay.setCustomProfile(url, name: profile?.name, for: id)
        Log.info(colorLog, "Display \(id): color profile set to \(profile?.name ?? "the factory default")")
        let key = displayKey(for: id)
        let path = profile?.path
        onMain { [self] in
            SettingsStore.shared.updateDisplay(key) { $0.colorProfilePath = path }
            // The profile's vcgt becomes the display's new base table: re-read it once ColorSync applied it.
            scheduleRecapture(reason: "color profile changed")
        }
    }

    // MARK: - Threading helpers

    /// Runs `body` on the main actor — synchronously when already on the main thread.
    private func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    @MainActor private var overlayController: OverlayController {
        if let existing = overlays { return existing }
        let created = OverlayController()
        overlays = created
        return created
    }

    @MainActor private var xdrController: XDRController {
        if let existing = xdr { return existing }
        let created = XDRController()
        created.onTriggerReady = { [weak self] id in self?.xdrTriggerReady(id) }
        xdr = created
        return created
    }

    // MARK: - Display facts (any thread)

    private func displayKey(for id: DisplayID) -> DisplayKey {
        if let key = shared.read({ $0.keys[id] }) { return key }
        return DisplayKey.make(for: id)
    }

    private func kind(of id: DisplayID) -> DisplayKind {
        if Thread.isMainThread, let known = AppState.shared.display(id)?.kind { return known }
        if let cached = shared.read({ $0.kinds[id] }) { return cached }
        let classified = DisplayClassifier.kind(of: id)
        shared.write { $0.kinds[id] = classified }
        return classified
    }

    /// Potential EDR headroom: live on the main thread (and cached), cached elsewhere.
    private func potentialHeadroom(for id: DisplayID) -> Double {
        if Thread.isMainThread, let live = MainActor.assumeIsolated({ ScreenLookup.potentialHeadroom(for: id) }) {
            shared.write { $0.headroom[id] = live }
            return live
        }
        return shared.read { $0.headroom[id] } ?? 1
    }

    private func clampXDR(_ requested: Double, for id: DisplayID) -> Double {
        guard requested > 1.001 else { return 1 }
        let limit = maxXDRBoost(for: id)
        guard limit > 1.001 else { return 1 }
        return min(requested, limit)
    }

    // MARK: - Gamma

    /// Every adjustment reaches the table through here (Settings, presets, imports, launch), so the range clamp and the
    /// visibility floor (GammaComposer.channelGains) apply to all of them, whatever the stored values are.
    @MainActor private func gammaInputs(for id: DisplayID, key: DisplayKey) -> GammaInputs {
        var inputs = GammaInputs()
        let dimming = dimmingPlan(for: id)
        if !suspendedAdjustments.contains(key) {
            inputs.adjustment = shared.read { $0.settings.adjustment(for: key) }.sanitized
            if !inputs.adjustment.isIdentity {
                inputs.minimumLevel = shared.read { $0.settings.effectiveMinimumSoftwareBrightness }
                switch dimming {
                case .gamma(let level), .overlay(let level): inputs.dimming = level
                case .none: break
                }
            }
        }
        if case .gamma(let level) = dimming { inputs.brightness = level }
        if case .gamma(let factor) = xdrPlan(for: id), xdr?.isTriggerReady(id) == true { inputs.xdrGain = factor }
        return inputs
    }

    /// Recomputes what the display's table must express and hands it to the gamma queue.
    @MainActor private func updateGamma(for id: DisplayID) {
        let key = knownDisplays[id]?.key ?? displayKey(for: id)
        guard supportsGamma(id) else {
            let adjusted = !shared.read { $0.settings.adjustment(for: key) }.isIdentity
            if adjusted, loggedUnsupported.insert(id).inserted {
                Log.info(colorLog, "Display \(id) has no gamma table; its color adjustments cannot be applied")
            }
            return
        }
        gamma.setInputs(gammaInputs(for: id, key: key), for: id)
    }

    // MARK: - Dimming

    private enum DimmingPlan {
        case none
        case gamma(Double)
        case overlay(Double)
    }

    @MainActor private func dimmingPlan(for id: DisplayID) -> DimmingPlan {
        guard let requested = shared.read({ $0.softwareLevels[id] }), requested < 0.9995 else { return .none }
        let (method, floor) = shared.read { ($0.settings.dimmingMethod, $0.settings.effectiveMinimumSoftwareBrightness) }
        let level = max(requested, floor)
        guard level < 0.9995 else { return .none }
        // The overlay is the fallback wherever gamma tables are unavailable (virtual / AirPlay / Sidecar).
        return method == .gamma && supportsGamma(id) ? .gamma(level) : .overlay(level)
    }

    @MainActor private func renderDimming(for id: DisplayID) {
        switch dimmingPlan(for: id) {
        case .none, .gamma:
            overlays?.setDim(alpha: nil, for: id)
        case .overlay(let level):
            // Window compositing blends the gamma-encoded signal, so alpha = 1 - level scales it exactly like the
            // gamma method scales the table: both methods look the same for the same level (and the encoding is
            // already roughly perceptual, so no extra curve is needed).
            overlayController.setDim(alpha: CGFloat(1 - level), for: id)
        }
        updateGamma(for: id)
    }

    // MARK: - XDR

    private enum XDRPlan {
        case off
        case overlay(Double)
        case gamma(Double)
    }

    @MainActor private func xdrPlan(for id: DisplayID) -> XDRPlan {
        guard let factor = shared.read({ $0.xdrFactors[id] }), factor > 1.001 else { return .off }
        let method = shared.read { $0.settings.xdrMethod }
        return method == .gamma && supportsGamma(id) ? .gamma(factor) : .overlay(factor)
    }

    @MainActor private func renderXDR(for id: DisplayID) {
        switch xdrPlan(for: id) {
        case .off:
            let mode = xdr?.mode(for: id)
            updateGamma(for: id)
            guard let mode else { return }
            if mode == .trigger {
                // Drop the > 1 gamma gain before the EDR trigger disappears so highlights don't clip in between.
                gamma.afterPendingWork { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.removeXDRWindowIfOff(id) }
                    }
                }
            } else {
                xdr?.remove(id)
            }
        case .overlay(let factor):
            showXDR(.overlay, factor: factor, for: id)
        case .gamma(let factor):
            showXDR(.trigger, factor: factor, for: id)
        }
    }

    @MainActor private func showXDR(_ mode: XDRController.Mode, factor: Double, for id: DisplayID) {
        if case .metalUnavailable = xdrController.show(mode, factor: factor, for: id) {
            shared.write { $0.xdrFactors[id] = nil }
            xdr?.remove(id)
            AppState.shared.report(EkranError("Metal is not available on this Mac, so XDR brightness can't be enabled."),
                                   context: "XDR brightness")
        }
        updateGamma(for: id)
    }

    @MainActor private func removeXDRWindowIfOff(_ id: DisplayID) {
        guard case .off = xdrPlan(for: id) else { return }
        xdr?.remove(id)
    }

    /// The EDR trigger had time to open the headroom: apply (and once more, re-apply) the gamma gain.
    @MainActor private func xdrTriggerReady(_ id: DisplayID) {
        updateGamma(for: id)
        gamma.reapply(id)
    }

    /// Clamps or removes boosts that exceed what the display (or the settings) allow now.
    @MainActor private func enforceXDRLimits() {
        for (id, factor) in shared.read({ $0.xdrFactors }) {
            // Keep the boost while the display has no screen (asleep / reconfiguring) — it may come back.
            guard ScreenLookup.screen(for: id) != nil else { continue }
            let limit = maxXDRBoost(for: id)
            if limit <= 1.001 {
                shared.write { $0.xdrFactors[id] = nil }
                Log.info(colorLog, "Display \(id): XDR boost turned off (EDR headroom unavailable or XDR disabled)")
                renderXDR(for: id)
            } else if factor > limit + 0.0001 {
                shared.write { $0.xdrFactors[id] = limit }
                renderXDR(for: id)
            }
        }
    }

    // MARK: - Blackout

    @MainActor private func applyBlackout(_ enabled: Bool, for id: DisplayID) {
        if enabled {
            guard !shared.read({ $0.blackouts.contains(id) }) else { return }
            let name = AppState.shared.displayName(id)
            if let reason = blackoutRefusal(for: id) {
                AppState.shared.report(EkranError(reason), context: "Can't black out \(name)")
                return
            }
            shared.write { _ = $0.blackouts.insert(id) }
            overlayController.setBlackout(true, for: id)
            Log.info(colorLog, "Display \(id): blackout on")
            showUndoHint(forBlackoutOf: id, name: name)
        } else {
            overlays?.setBlackout(false, for: id)
            guard shared.write({ $0.blackouts.remove(id) }) != nil else { return }
            if blackoutsCoveringOnlyMenuBar().isEmpty { cancelMenuBarGuard() }
            Log.info(colorLog, "Display \(id): blackout off")
        }
        publishBlackouts()
    }

    /// THE blackout rule (ColorServicing.blackoutBlockReason, also enforced by setBlackout). nil = `id` may be
    /// blacked out now. The blackout window sits above the menu bar, the Ekran menu and every other window, so:
    ///  1. at least one screen a person can see has to stay uncovered;
    ///  2. with "Displays have separate Spaces" off, macOS draws the only menu bar — and with it the Ekran menu — on
    ///     the main screen (NSScreen.screens.first), so that screen has to stay uncovered as well.
    @MainActor private func blackoutRefusal(for id: DisplayID) -> String? {
        let current = shared.read { $0.blackouts }
        // Turning a blackout off is always allowed (and asking again for one that is on changes nothing).
        if current.contains(id) { return nil }
        guard let target = ScreenLookup.screen(for: id)?.displayID else { return "The display is not available right now." }
        let covered = coveredScreens(current).union([target])
        let visible = visibleScreens()
        if visible.isSubset(of: covered) {
            let blackedOutOthers = visible.subtracting([target])
            if blackedOutOthers.count == 1 { return "The other display is blacked out. Turn its blackout off first." }
            if blackedOutOthers.count > 1 { return "The other displays are blacked out. Turn blackout off on one of them first." }
            if !Set(NSScreen.screens.compactMap(\.displayID)).isSubset(of: covered) {
                return "Only virtual displays would stay visible. Ekran keeps at least one real display visible."
            }
            return "Ekran keeps at least one display visible. Connect another display to black this one out."
        }
        if !NSScreen.screensHaveSeparateSpaces, let menuBar = NSScreen.screens.first?.displayID, covered.contains(menuBar) {
            return "With “Displays have separate Spaces” turned off, the menu bar is only on \(screenName(menuBar)). Make another display the main display first."
        }
        return nil
    }

    /// Screens covered by the blackout windows of `ids` (mirror members — including HiDPI-mirrored panels — map to
    /// their set's screen).
    @MainActor private func coveredScreens(_ ids: Set<DisplayID>) -> Set<DisplayID> {
        Set(ids.compactMap { ScreenLookup.screen(for: $0)?.displayID })
    }

    /// Screens a person can see: backed by a non-virtual display, or a virtual mirror master (e.g. a HiDPI helper)
    /// shown through a non-virtual display that mirrors it.
    /// When no screen qualifies, only virtual displays are left: DisplayLink-style virtual devices (real monitors),
    /// other apps' dummies and Ekran's own virtual screens. Third-party ones can't be told apart, so they count; Ekran's
    /// own virtual screens and HiDPI helpers do not, unless another display mirrors them: nothing else shows them.
    /// Fails closed: if that leaves nothing (e.g. a headless Mac with only Ekran's screens, used over screen sharing),
    /// every screen counts, so the last uncovered screen can never be covered.
    @MainActor private func visibleScreens() -> Set<DisplayID> {
        let screens = NSScreen.screens.compactMap(\.displayID)
        let online = DisplayList.online()
        let physical = screens.filter { screenID in
            kind(of: screenID) != .virtual
                || online.contains { CGDisplayMirrorsDisplay($0) == screenID && kind(of: $0) != .virtual }
        }
        if !physical.isEmpty { return Set(physical) }
        let shown = screens.filter { screenID in
            !isEkranVirtual(screenID)
                || online.contains { $0 != screenID && CGDisplayMirrorsDisplay($0) == screenID && !isEkranVirtual($0) }
        }
        return Set(shown.isEmpty ? screens : shown)
    }

    /// One of Ekran's own virtual displays: a virtual screen or a HiDPI helper (both carry Ekran's vendor ID).
    @MainActor private func isEkranVirtual(_ id: DisplayID) -> Bool {
        AppState.shared.isOwnVirtualScreen(id) || CGDisplayVendorNumber(id) == EkranApp.virtualVendorID
    }

    /// The user-facing name of what a screen shows: the panel of a HiDPI helper, the physical display mirroring any
    /// other virtual master, otherwise the screen's own display.
    @MainActor private func screenName(_ screenID: DisplayID) -> String {
        let state = AppState.shared
        var id = state.physicalDisplay(for: screenID)
        if id == screenID, kind(of: screenID) == .virtual,
           let viewer = DisplayList.online().first(where: { CGDisplayMirrorsDisplay($0) == screenID && kind(of: $0) != .virtual }) {
            id = viewer
        }
        if state.display(id) != nil { return state.displayName(id) }
        return NSScreen.screens.first(where: { $0.displayID == screenID })?.localizedName ?? state.displayName(id)
    }

    /// Tells the user, on a screen they can still see, how to bring a blacked-out display back.
    @MainActor private func showUndoHint(forBlackoutOf id: DisplayID, name: String) {
        let covered = coveredScreens(shared.read { $0.blackouts })
        let visible = visibleScreens()
        let screens = NSScreen.screens
        // Where the user is looking (the pointer's screen), else the menu bar's screen, else any other. Only screens a
        // person can see that no blackout covers (blackoutRefusal leaves at least one); never an invisible one such
        // as an unmirrored virtual screen. Screens AppState knows show Ekran UI right now (a lit real display, or a
        // virtual master such a display mirrors) come first: a third-party virtual screen counted as visible may be
        // a dummy, and a display may be asleep.
        let mouse = NSEvent.mouseLocation
        var candidates = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.displayID.map { [$0] } ?? []
        candidates += screens.compactMap(\.displayID)
        let uncovered = candidates.filter { visible.contains($0) && !covered.contains($0) }
        guard let host = uncovered.first(where: { AppState.shared.canShowUI(on: $0) }) ?? uncovered.first else {
            Log.warning(colorLog, "Display \(id): no visible display is left uncovered to show how to undo the blackout")
            return
        }
        let text = "\(name) is blacked out. \(undoInstructions(forBlackoutOf: id))"
        // One run-loop turn later, so it replaces any shorter confirmation the caller shows on the same screen.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isBlackedOut(id) else { return }
            Services.osd?.showText(text, symbol: "moon.fill", on: host)
        }
    }

    /// "Use the Ekran menu…", mentioning a blackout hotkey when one is set up for the display.
    @MainActor private func undoInstructions(forBlackoutOf id: DisplayID) -> String {
        let key = AppState.shared.display(id)?.key ?? displayKey(for: id)
        let bindings = SettingsStore.shared.settings.hotkeys.filter(\.enabled)
        func combo(toggling target: DisplayKey?) -> KeyCombo? {
            bindings.lazy.compactMap { binding -> KeyCombo? in
                guard case .toggleBlackout(let bound) = binding.action, bound == target else { return nil }
                return binding.combo
            }.first
        }
        if let combo = combo(toggling: key) {
            return "Press \(combo.displayString) or use the Ekran menu to turn it back on."
        }
        // An unscoped hotkey acts on the display under the pointer. That finds displays with a screen of their own and
        // HiDPI-mirrored panels, but not members of a hardware mirror set (the pointer finds their master).
        if let combo = combo(toggling: nil), let screenID = ScreenLookup.screen(for: id)?.displayID,
           AppState.shared.physicalDisplay(for: screenID) == id {
            return "Press \(combo.displayString) with the pointer on it, or use the Ekran menu to turn it back on."
        }
        return "Use the Ekran menu to turn it back on."
    }

    /// Lifts blackouts that display changes made unsafe: all of them at once when no visible screen is left uncovered,
    /// and the one on the main screen when that screen holds the only menu bar ("Displays have separate Spaces" off),
    /// e.g. after a blacked-out display became the main display.
    @MainActor private func enforceBlackoutSafety() {
        let blackouts = shared.read { $0.blackouts }
        guard !blackouts.isEmpty else {
            cancelMenuBarGuard()
            return
        }
        // No screens at all only happens briefly during a reconfiguration: nothing is covered then.
        guard !NSScreen.screens.isEmpty else { return }
        if visibleScreens().isSubset(of: coveredScreens(blackouts)) {
            cancelMenuBarGuard()
            liftBlackouts(blackouts, message: "Blackout was turned off because no other display is visible.")
        } else if !blackoutsCoveringOnlyMenuBar().isEmpty {
            // The main role can move for a moment during a reconfiguration (HiDPI mirroring hands it to its helper
            // only after mirroring started): lift only if the only menu bar is still covered a little later.
            scheduleMenuBarGuard()
        } else {
            cancelMenuBarGuard()
        }
    }

    /// Schedules the menu-bar blackout safety net on the main run loop in `.common` modes (so menus, drags and modal
    /// sessions cannot stall it). Repeated calls postpone the lift up to `menuBarGuardMaximumWait` from the first
    /// scheduling, so continuous display reconciles cannot push the lift back forever.
    @MainActor private func scheduleMenuBarGuard() {
        guard started else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let since = menuBarGuardSince ?? now
        let deadline = since + Self.menuBarGuardMaximumWait
        if menuBarGuardTimer?.isValid == true, now >= deadline {
            return
        }
        let fireAt = min(now + Self.menuBarGuardDelay, deadline)
        if menuBarGuardTimer?.isValid == true, let current = menuBarGuardFireUptime, fireAt <= current {
            return
        }
        menuBarGuardTimer?.invalidate()
        menuBarGuardSince = since
        menuBarGuardFireUptime = fireAt
        menuBarGuardTimer = MainRunLoop.schedule(after: max(0, fireAt - now), inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.liftBlackoutsCoveringOnlyMenuBar() }
        }
    }

    @MainActor private func cancelMenuBarGuard() {
        menuBarGuardTimer?.invalidate()
        menuBarGuardTimer = nil
        menuBarGuardSince = nil
        menuBarGuardFireUptime = nil
    }

    /// Blackouts covering the main screen while it holds the only menu bar ("Displays have separate Spaces" off).
    @MainActor private func blackoutsCoveringOnlyMenuBar() -> Set<DisplayID> {
        guard !NSScreen.screensHaveSeparateSpaces, let menuBar = NSScreen.screens.first?.displayID else { return [] }
        return shared.read { $0.blackouts }.filter { ScreenLookup.screen(for: $0)?.displayID == menuBar }
    }

    @MainActor private func liftBlackoutsCoveringOnlyMenuBar() {
        cancelMenuBarGuard()
        guard started else { return }
        let lifted = blackoutsCoveringOnlyMenuBar()
        guard !lifted.isEmpty else { return }
        let names = lifted.sorted().map { AppState.shared.displayName($0) }.joined(separator: ", ")
        liftBlackouts(lifted, message: "Blackout was turned off on \(names) because it now shows the only menu bar.")
    }

    @MainActor private func liftBlackouts(_ ids: Set<DisplayID>, message: String) {
        shared.write { $0.blackouts.subtract(ids) }
        for id in ids { overlays?.setBlackout(false, for: id) }
        if blackoutsCoveringOnlyMenuBar().isEmpty { cancelMenuBarGuard() }
        publishBlackouts()
        Log.warning(colorLog, "Blackout turned off on \(ids.sorted()) after a display change: \(message)")
        AppState.shared.notify(message)
    }

    private func publishBlackouts() {
        let current = shared.read { $0.blackouts }
        AppState.shared.mutate { state in
            if state.blackedOut != current { state.blackedOut = current }
        }
    }

    // MARK: - Restore

    /// `waitForTables` blocks the main thread until the gamma queue restored the tables — only at quit.
    @MainActor private func restoreSystemColorsNow(waitForTables: Bool) {
        cancelMenuBarGuard()
        shared.write { state in
            state.softwareLevels.removeAll()
            state.xdrFactors.removeAll()
            state.blackouts.removeAll()
        }
        // Persisted adjustments stay in settings but are not re-applied (e.g. on wake) until edited again.
        suspendedAdjustments.formUnion(knownDisplays.values.map(\.key))
        gamma.restoreColorSync(wait: waitForTables)
        overlays?.removeAll()
        xdr?.removeAll()
        publishBlackouts()
        Log.info(colorLog, "System colors restored; dimming, blackout and XDR overlays removed")
    }

    // MARK: - Displays

    /// Diffs the online displays against the known ones: forgets removed displays, captures the original
    /// table of new ones and re-fits every overlay.
    @MainActor private func reconcileDisplays() {
        let online = DisplayList.online()
        var current: [DisplayID: KnownDisplay] = [:]
        for id in online { current[id] = KnownDisplay.current(id, previous: knownDisplays[id]) }
        // A display ID reused by a different display counts as removed + added.
        let removed = knownDisplays.filter { id, known in current[id]?.fingerprint != known.fingerprint }.map(\.key)
        let added = current.filter { id, now in knownDisplays[id]?.fingerprint != now.fingerprint }.map(\.key)
        knownDisplays = current
        for id in removed { forgetDisplay(id) }
        refreshDisplayCaches(online)
        for id in added.sorted() {
            gamma.captureOriginal(for: id)
            updateGamma(for: id)
            Log.info(colorLog, "Display \(id) connected")
        }
        enforceXDRLimits()
        overlays?.sync()
        xdr?.sync()
        enforceBlackoutSafety()
    }

    @MainActor private func forgetDisplay(_ id: DisplayID) {
        gamma.forget(id)
        let wasBlackedOut = shared.write { state -> Bool in
            state.softwareLevels[id] = nil
            state.xdrFactors[id] = nil
            state.headroom[id] = nil
            state.kinds[id] = nil
            state.keys[id] = nil
            return state.blackouts.remove(id) != nil
        }
        overlays?.remove(id)
        xdr?.remove(id)
        loggedUnsupported.remove(id)
        if wasBlackedOut { publishBlackouts() }
        Log.info(colorLog, "Display \(id) disconnected")
    }

    @MainActor private func refreshDisplayCaches(_ ids: [DisplayID]) {
        let previous = shared.read { (kinds: $0.kinds, headroom: $0.headroom) }
        var kinds: [DisplayID: DisplayKind] = [:]
        var headroom: [DisplayID: Double] = [:]
        var keys: [DisplayID: DisplayKey] = [:]
        for id in ids {
            kinds[id] = AppState.shared.display(id)?.kind ?? previous.kinds[id] ?? DisplayClassifier.kind(of: id)
            headroom[id] = ScreenLookup.potentialHeadroom(for: id) ?? previous.headroom[id]
            keys[id] = knownDisplays[id]?.key ?? DisplayKey.make(for: id)
        }
        shared.write { state in
            state.kinds = kinds
            state.headroom = headroom
            state.keys = keys
        }
    }

    // MARK: - Reapply

    @MainActor private func reapplyEverything(reason: String) {
        guard started else { return }
        // Re-fits overlays and XDR windows to the current screens as part of the diff.
        reconcileDisplays()
        for id in knownDisplays.keys { renderDimming(for: id) }
        for id in shared.read({ Array($0.xdrFactors.keys) }) { renderXDR(for: id) }
        xdr?.redrawAll()
        gamma.reapplyAll()
        Log.debug(colorLog, "Re-applied gamma tables and overlays (\(reason))")
    }

    /// Schedules re-applies after an event. Requests from different events are merged: a re-apply already
    /// due within 0.25 s of a requested time covers it (nothing pending is cancelled).
    @MainActor private func scheduleReapply(after delays: [TimeInterval], reason: String) {
        let now = Date()
        pendingReapplies.removeAll { $0.deadline < now || $0.item.isCancelled }
        for delay in delays {
            let deadline = now.addingTimeInterval(delay)
            guard !pendingReapplies.contains(where: { abs($0.deadline.timeIntervalSince(deadline)) < 0.25 }) else { continue }
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.reapplyEverything(reason: reason) }
            }
            pendingReapplies.append((deadline, item))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    // MARK: - Profiles

    @MainActor private func colorSyncProfilesChanged() {
        catalog.invalidate()
        guard started else { return }
        // Recapturing restores ColorSync's tables, which can echo this notification; ignore echoes.
        guard Date().timeIntervalSince(lastRecapture) > 2 else { return }
        scheduleRecapture(reason: "display profile changed")
    }

    @MainActor private func scheduleRecapture(reason: String) {
        recaptureDebouncer.call { [weak self] in
            MainActor.assumeIsolated { self?.recaptureOriginals(reason: reason) }
        }
    }

    @MainActor private func recaptureOriginals(reason: String) {
        guard started else { return }
        lastRecapture = Date()
        Log.info(colorLog, "Re-reading the base gamma tables (\(reason))")
        gamma.recaptureOriginals(displays: Array(knownDisplays.keys))
    }

    // MARK: - Observation

    @MainActor private func observe() {
        // didChange fires on the main thread once the store holds the new settings.
        SettingsStore.shared.didChange
            .sink { [weak self] settings in
                guard let self else { return }
                self.shared.write { $0.settings = ColorSettingsSnapshot(settings) }
                self.onMain { self.settingsDidChange(settings) }
            }
            .store(in: &cancellables)

        let events = AppEvents.shared
        events.displaysChanged
            .sink { [weak self] _ in self?.onMain { self?.displaysDidChange() } }
            .store(in: &cancellables)
        events.systemDidWake.merge(with: events.screensDidWake)
            .sink { [weak self] _ in self?.onMain { self?.systemDidWake() } }
            .store(in: &cancellables)

        // Screen arrangement / resolution changes (also covers displays the display service hasn't reported yet).
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                self?.screenChangeDebouncer.call { [weak self] in
                    MainActor.assumeIsolated { self?.screenParametersDidChange() }
                }
            }
            .store(in: &cancellables)

        // ColorSync profile assignments (System Settings, other apps, our own setProfile) and installed profiles.
        let profilesName = Notification.Name(kColorSyncDisplayDeviceProfilesNotification.takeUnretainedValue() as String)
        let repositoryName = Notification.Name(kColorSyncProfileRepositoryChangeNotification.takeUnretainedValue() as String)
        colorSyncRelay = DistributedNotificationRelay(names: [profilesName, repositoryName]) { [weak self] name in
            MainThread.run {
                MainActor.assumeIsolated {
                    if name == profilesName {
                        self?.colorSyncProfilesChanged()
                    } else {
                        self?.catalog.invalidate()
                    }
                }
            }
        }
    }

    @MainActor private func unobserve() {
        cancellables.removeAll()
        colorSyncRelay?.invalidate()
        colorSyncRelay = nil
        pendingReapplies.forEach { $0.item.cancel() }
        pendingReapplies.removeAll()
        screenChangeDebouncer.cancel()
        recaptureDebouncer.cancel()
        cancelMenuBarGuard()
    }

    @MainActor private func displaysDidChange() {
        guard started else { return }
        reconcileDisplays()
        // Mode changes and reconnects can reset tables a little after the change is reported.
        scheduleReapply(after: [0.3, 1.5], reason: "display configuration changed")
    }

    @MainActor private func systemDidWake() {
        guard started else { return }
        reconcileDisplays()
        xdr?.redrawAll()
        scheduleReapply(after: [1.0, 3.0], reason: "wake")
    }

    @MainActor private func screenParametersDidChange() {
        guard started else { return }
        reconcileDisplays()
        scheduleReapply(after: [0.5], reason: "screen parameters changed")
    }

    @MainActor private func settingsDidChange(_ new: AppSettings) {
        guard started else { return }
        let old = lastSettings
        lastSettings = new
        guard let old, old != new else { return }

        // Color adjustments edited directly in settings (Settings UI, presets, import, reset).
        for (id, known) in knownDisplays where old.displays[known.key]?.colorAdjustment != new.displays[known.key]?.colorAdjustment {
            suspendedAdjustments.remove(known.key)
            updateGamma(for: id)
        }

        let before = old.brightness
        let after = new.brightness
        if before.softwareDimmingMethod != after.softwareDimmingMethod
            || before.minimumSoftwareBrightness != after.minimumSoftwareBrightness {
            if before.softwareDimmingMethod != after.softwareDimmingMethod {
                Log.info(colorLog, "Software dimming method changed to \(after.softwareDimmingMethod.label)")
            }
            // renderDimming switches each dimmed display to the new method and cleans up the old one.
            for id in shared.read({ Array($0.softwareLevels.keys) }) { renderDimming(for: id) }
            if before.minimumSoftwareBrightness != after.minimumSoftwareBrightness {
                // The minimum also bounds how far color gains may darken any display, dimmed or not.
                for id in knownDisplays.keys { updateGamma(for: id) }
            }
        }
        if before.xdrMethod != after.xdrMethod {
            Log.info(colorLog, "XDR upscaling method changed to \(after.xdrMethod.label)")
            for id in shared.read({ Array($0.xdrFactors.keys) }) { renderXDR(for: id) }
        }
        let xdrPermissionChanged = knownDisplays.values.contains { known in
            (old.displays[known.key]?.xdrAllowed ?? true) != (new.displays[known.key]?.xdrAllowed ?? true)
        }
        if before.xdrMaxBoost != after.xdrMaxBoost || xdrPermissionChanged {
            enforceXDRLimits()
        }
    }
}

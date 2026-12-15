import Foundation
import CoreGraphics
import EkranCore

/// Arrangement-level state protected for one set of connected displays.
struct ProtectedLayout: Codable, Equatable {
    /// Physical display keys online when the layout was captured.
    var displays: [DisplayKey] = []
    var mainDisplay: DisplayKey?
    /// Origins (global CG points) of the displays that take part in the arrangement, keyed by the physical
    /// display key (a HiDPI-mirrored display is represented by its helper's position).
    var origins: [DisplayKey: PointSpec] = [:]
    /// Mirror → master pairs (physical display keys; HiDPI helper mirroring is not included).
    var mirrors: [DisplayKey: DisplayKey] = [:]
    var capturedAt: Date = Date()
}

/// Contents of protection.json. Layouts are kept per display set (signature = sorted display keys), so
/// switching between e.g. a home and an office setup never overwrites the other setup's arrangement.
struct ProtectionData: Codable, Equatable {
    var layouts: [String: ProtectedLayout] = [:]
}

/// Configuration protection: re-applies resolution, rotation, HDR, color profile (from DisplaySettings, kept
/// by the display/color services) and main display, arrangement and mirroring (own store) when the system
/// changes them (reconnects, wake, other apps).
///
/// Loop prevention: at most 3 enforcement attempts per display per 60 s, and events caused by our own
/// enforcement or by preset application are ignored (flag + time window). A resolution that keeps being changed
/// back outside Ekran (within 10 s of a restore, or at the rate limit) is adopted instead of fought, and all
/// permanent enforcement and layout capture pause while any tentative mode change is waiting for confirmation. A hidden
/// or unusual mode (one that may leave a physical display dark) is never re-applied or adopted, because restores skip
/// the Keep/Revert panel. HiDPI mirroring setups of the virtual screen service are waited out: their fix-ups are not
/// recorded as user changes and are never fought; helper-only display additions and removals (tracked via
/// `knownHelperKeys`) are not treated as topology changes; queued captures and adoption wait until an active setup
/// finishes (bounded by `hiDPIMaxWait` + `hiDPIGrace`); afterwards the configuration is checked (automatic setup
/// after a connection/wake/launch) or recorded (user change).
///
/// Configuration change kinds (`AppEvents.userChangedConfiguration`):
/// - `.layout` (main display, arrangement, mirroring, and explicit automation `noteUserChange()` calls): supersedes
///   outstanding enforcement and becomes the protected layout — captured after 1 s, or deferred via `pendingCapture`
///   while suppressed or while a mode waits for confirmation. A later non-helper display-set change or system wake
///   cancels a queued capture and clears any deferred `pendingCapture`, so an earlier layout never overwrites the
///   new or woken topology.
/// - `.property` (confirmed mode, Keep, rotation): opens a user-change window so its own display events are ignored,
///   and captures settled origins after 1 s when no enforcement is outstanding; otherwise sets `captureAfterSettle`
///   and postpones scheduled enforcement past the window without cancelling it.
/// - `.settleOnly` (tentative mode switch, revert, unconfirmed-mode recovery, kept-mode re-apply, HDR): opens a
///   separate `settleUntil` window so its own display events are ignored without capturing or cancelling outstanding
///   enforcement, only postponing scheduled launch/enforcement timers past the settle window.
///
/// Pending adoption (`pendingAdopt`): while protection is waiting to adopt the current configuration after being
/// enabled during suppression, pending mode confirmation or a HiDPI setup, enforcement and non-`.adopt` captures do
/// not run (including `hiDPIWatchTick`, `enforce`, and `scheduleCapture`), and any unscheduled `pendingAdopt`
/// self-heals once ready so stale pre-disable targets are never enforced or persisted.
///
/// Resume rules when the last pending mode change ends (on the next `.common` run-loop turn, when not suppressed and
/// not enforcing):
/// 1. `pendingAdopt` (protection enabled while pending): adopts the settled configuration after 1 s;
/// 2. `pendingCapture` (deliberate layout change not superseded by a later non-helper topology change or wake):
///    captures after 1 s;
/// 3. `enforcementDeferred` (launch, wake, hotplug, external display change, or paused enforcement): enforces once
///    `ownChangeUntil`, `userChangeUntil` and `settleUntil` have elapsed (any `captureAfterSettle` runs after it);
/// 4. `captureAfterSettle`: captures settled origins after 1 s.
///
/// All methods run on the main thread.
final class ConfigurationProtection {
    private enum ScheduledCapture {
        case layout
        case property
        case adopt
    }

    private let store = JSONStore<ProtectionData>(fileName: "protection.json", defaultValue: ProtectionData())
    private var data = ProtectionData()
    private let enforceTimer = MainTimer()
    private let captureTimer = MainTimer()
    private let launchTimer = MainTimer()
    private var limiter = RateLimiter<DisplayKey>(limit: 3, window: 60)
    private var failureToasts = RateLimiter<String>(limit: 1, window: 300)
    /// When protection last restored the mode of a display. A display whose mode is changed back again shortly
    /// after is being changed on purpose (the user in System Settings, another app): its mode is adopted instead.
    private var lastModeEnforcement: [DisplayKey: Date] = [:]
    private static let modeFightWindow: TimeInterval = 10
    /// The hidden or unusual mode last logged as not restored or not adopted, per display (logged once per mode).
    private var riskyModeNotes: [DisplayKey: DisplayModeSpec] = [:]
    private var enforcement: ActionSequence?
    private var enforcementPass: Pass?
    /// Events until this date are considered side effects of protection's own changes or automation runs.
    private var ownChangeUntil = Date.distantPast
    /// A deliberate layout change through Ekran is settling — do not fight it.
    private var layoutChangeUntil = Date.distantPast
    /// A confirmed per-display property change (mode, Keep, rotation) is settling — ignore its own display events.
    private var propertyChangeUntil = Date.distantPast
    /// A session-only or non-layout change (tentative switch, revert, recovery, kept-mode re-apply, HDR) is settling.
    private var settleUntil = Date.distantPast
    /// > 0 while a preset or an automation rule runs (protection must not fight it).
    private var suppressionDepth = 0
    /// A deliberate layout change waiting to be captured when suppression or pending mode confirmation ends.
    private var pendingCapture = false
    /// A confirmed property change whose settled origins should be captured once outstanding enforcement,
    /// suppression or pending confirmation finishes.
    private var captureAfterSettle = false
    /// Protection was turned on while a mode waited for confirmation, automation ran or a HiDPI setup was in
    /// progress → adopt once that ends.
    private var pendingAdopt = false
    /// An enforcement was requested while suppressed, pending or paused → verify when ready.
    private var enforcementDeferred = false
    /// Displays skipped by `enforceDisplayProperties` due to an active `AppState.unconfirmedModeKeys` record
    /// (without an interactive pending panel), so their protected properties are re-enforced once recovery clears it.
    private var deferredUnconfirmedKeys = Set<DisplayKey>()
    /// Display keys known to be HiDPI mirror helpers (persisted across teardown until the helper's removal refresh
    /// has been classified, and maintained even while protection is disabled).
    private var knownHelperKeys = Set<DisplayKey>()
    private var scheduledCapture: ScheduledCapture?
    private var isEnforcing = false
    private var running = false
    /// HiDPI mirroring being set up by the virtual screen service (helper screen → mirror → main display and
    /// position fix-ups) is neither a user change nor something to fight: while a setup runs, and `hiDPIGrace`
    /// seconds after it, configuration events are not recorded and enforcement waits.
    private let hiDPIWatchTimer = MainTimer()
    private var hiDPIBusyUntil = Date.distantPast
    private var hiDPIBusySince: Date?
    /// Last display connection, wake or launch: a HiDPI setup shortly after one is automatic, not user intent.
    private var lastSystemEventAt = Date.distantPast
    private static let maxStoredLayouts = 24
    private static let hiDPIGrace: TimeInterval = 3
    private static let hiDPIMaxWait: TimeInterval = 15
    private static let systemEventWindow: TimeInterval = 20

    private var settings: ProtectionSettings { SettingsStore.shared.settings.protection }
    var isEnabled: Bool { settings.enabled }
    private var hasPendingModeChange: Bool { !AppState.shared.pendingModeChanges.isEmpty }
    private var userChangeUntil: Date { max(layoutChangeUntil, propertyChangeUntil) }

    // MARK: Lifecycle

    func start() {
        running = true
        data = store.load()
        lastSystemEventAt = Date()
        knownHelperKeys = currentHelperKeys(in: AppState.shared.displays)
        guard isEnabled else { return }
        // Displays were enumerated before we subscribed; check once after things settle.
        launchTimer.schedule(after: 2.5) { [weak self] in
            guard let self, self.running, self.isEnabled else { return }
            if self.suppressionDepth > 0 {
                self.enforcementDeferred = true
                self.enforceTimer.cancel()
                return
            }
            if self.hasPendingModeChange {
                self.enforcementDeferred = true
                self.pendingCapture = false
                self.enforceTimer.cancel()
                return
            }
            let now = Date()
            if self.currentLayout() == nil,
               now >= max(self.ownChangeUntil, max(self.userChangeUntil, self.settleUntil)) {
                self.capture(reason: "first run")
            }
            self.enforce(reason: "launch")
        }
    }

    func stop() {
        running = false
        launchTimer.cancel()
        enforceTimer.cancel()
        cancelCapture()
        hiDPIWatchTimer.cancel()
        cancelEnforcement()
        enforcementDeferred = false
        pendingCapture = false
        captureAfterSettle = false
        pendingAdopt = false
        deferredUnconfirmedKeys.removeAll()
        knownHelperKeys.removeAll()
        store.saveNow(data)
    }

    // MARK: Events

    /// AppEvents.displaysChanged: updates `knownHelperKeys` (even while disabled, pruning once the change has been
    /// processed) and enforces once the system settled (1.5 s after the last change). Helper-only additions and
    /// removals go through the same HiDPI-settle and change-window checks as empty refreshes; non-helper topology
    /// changes cancel any queued non-`.adopt` capture and clear `pendingCapture` while suppressed or pending.
    func displaysChanged(_ change: DisplayChange) {
        guard running else { return }
        let hasTopologyChange = hasNonHelperTopologyChange(change)
        defer {
            knownHelperKeys.formIntersection(Set(change.current.map(\.key)))
        }
        guard isEnabled else { return }
        let now = Date()
        if change.added.contains(where: { !knownHelperKeys.contains($0.key) }) { lastSystemEventAt = now }
        let hiDPIBusy = checkHiDPIActivity()

        // Without added or removed non-helper displays, events while a HiDPI setup settles or inside Ekran's or the
        // user's change windows are side effects of those changes and must not schedule or defer enforcement.
        if !hasTopologyChange {
            if hiDPIBusy && (Displays.hiDPISetupPending || captureTimer.isScheduled) {
                Log.debug(automationLog, "Protection: ignoring display change while HiDPI mirroring settles")
                return
            }
            if isEnforcing || now < ownChangeUntil {
                Log.debug(automationLog, "Protection: ignoring display change caused by Ekran")
                return
            }
            if now < userChangeUntil {
                Log.debug(automationLog, "Protection: ignoring display change caused by a user change")
                return
            }
            if now < settleUntil {
                Log.debug(automationLog, "Protection: ignoring display change while a mode or HDR change settles")
                return
            }
        } else {
            cancelQueuedCaptureForSystemEvent()
        }

        if suppressionDepth > 0 {
            enforcementDeferred = true
            if hasTopologyChange { pendingCapture = false }
            enforceTimer.cancel()
            return
        }
        if hasPendingModeChange {
            enforcementDeferred = true
            pendingCapture = false
            enforceTimer.cancel()
            return
        }
        scheduleEnforce(after: 1.5, reason: "display change", now: now)
    }

    /// AppEvents.systemDidWake: cancels any queued non-`.adopt` capture, clears `pendingCapture` while suppressed
    /// or pending so pre-wake layout changes never overwrite a woken topology, and schedules enforcement once settled.
    func systemDidWake() {
        guard running, isEnabled else { return }
        let now = Date()
        lastSystemEventAt = now
        cancelQueuedCaptureForSystemEvent()
        if suppressionDepth > 0 {
            enforcementDeferred = true
            pendingCapture = false
            enforceTimer.cancel()
            return
        }
        if hasPendingModeChange {
            enforcementDeferred = true
            pendingCapture = false
            enforceTimer.cancel()
            return
        }
        scheduleEnforce(after: 1.5, reason: "wake", now: now)
    }

    /// AppEvents.userChangedConfiguration: classifies Ekran's configuration changes by kind.
    func userChangedConfiguration(_ change: ConfigurationChange) {
        guard running else { return }
        // Changes made by our own enforcement are not user intent.
        if isEnforcing { return }
        switch change.kind {
        case .layout:
            // Neither are the main display / position fix-ups of a HiDPI setup (its end is handled on its own).
            if isEnabled, checkHiDPIActivity() {
                Log.debug(automationLog, "Protection: not recording a change made while HiDPI mirroring is being set up")
                return
            }
            noteUserChange()
        case .property:
            if isEnabled, checkHiDPIActivity() {
                Log.debug(automationLog, "Protection: not recording a change made while HiDPI mirroring is being set up")
                return
            }
            notePropertyChange()
        case .settleOnly:
            noteSettleOnlyChange()
        }
    }

    /// Records a user-intended change of main display, mirroring or arrangement (also called by automation
    /// code paths in case the display service does not report it). During a preset/rule run or while a mode
    /// waits for confirmation, the capture happens once that ends.
    func noteUserChange() {
        guard running else { return }
        let until = Date().addingTimeInterval(2.5)
        if until > layoutChangeUntil { layoutChangeUntil = until }
        enforceTimer.cancel()
        if suppressionDepth > 0 {
            pendingCapture = true
            captureAfterSettle = false
            return
        }
        enforcementDeferred = false
        if hasPendingModeChange {
            if isEnabled { pendingCapture = true }
            captureAfterSettle = false
            cancelCapture()
            return
        }
        guard isEnabled else { return }
        captureAfterSettle = false
        if pendingAdopt {
            scheduleCapture(after: 1.0, kind: .adopt) { [weak self] in self?.adoptCurrentConfiguration() }
        } else {
            scheduleCapture(after: 1.0, kind: .layout) { [weak self] in self?.capture(reason: "user change") }
        }
    }

    /// Confirmed per-display property change (permanent mode, Keep, rotation): captures settled origins right away
    /// when no enforcement is outstanding, otherwise defers origin capture until after the outstanding enforcement,
    /// suppression or pending confirmation completes (postponing scheduled enforcement past the user-change window).
    private func notePropertyChange() {
        let until = Date().addingTimeInterval(2.5)
        if until > propertyChangeUntil { propertyChangeUntil = until }
        guard isEnabled else { return }
        let enforcementOutstanding = hasPendingModeChange || suppressionDepth > 0 || enforcementDeferred
            || launchTimer.isScheduled || enforceTimer.isScheduled || enforcement != nil || isEnforcing
        if enforcementOutstanding {
            captureAfterSettle = true
            let postponeTo = propertyChangeUntil.addingTimeInterval(0.2)
            launchTimer.postpone(until: postponeTo)
            enforceTimer.postpone(until: postponeTo)
            return
        }
        captureAfterSettle = false
        if pendingAdopt {
            scheduleCapture(after: 1.0, kind: .adopt) { [weak self] in self?.adoptCurrentConfiguration() }
        } else if captureTimer.isScheduled, scheduledCapture == .layout {
            scheduleCapture(after: 1.0, kind: .layout) { [weak self] in self?.capture(reason: "user change") }
        } else {
            scheduleCapture(after: 1.0, kind: .property) { [weak self] in self?.capture(reason: "configuration change") }
        }
    }

    /// Session-only or non-layout change (tentative mode switch, revert, recovery, kept-mode re-apply, HDR):
    /// opens a settle window without capturing or cancelling enforcement, postponing scheduled timers past it.
    private func noteSettleOnlyChange() {
        let until = Date().addingTimeInterval(2.5)
        if until > settleUntil { settleUntil = until }
        let postponeTo = settleUntil.addingTimeInterval(0.2)
        launchTimer.postpone(until: postponeTo)
        enforceTimer.postpone(until: postponeTo)
    }

    /// Called when `AppState.pendingModeChanges` becomes non-empty or empty. Permanent enforcement and layout
    /// capture pause while any tentative resolution change is waiting for confirmation, so protection neither
    /// promotes a session-only mode nor records shifted unconfirmed display origins.
    func pendingModeChangesChanged(isEmpty: Bool) {
        guard running else { return }
        if !isEmpty {
            if launchTimer.isScheduled || enforceTimer.isScheduled || enforcement != nil {
                enforcementDeferred = true
            }
            launchTimer.cancel()
            enforceTimer.cancel()
            cancelEnforcement()
            deferQueuedCapture()
            return
        }
        // One run-loop turn later: after Keep/Revert finishes its synchronous didChangeConfiguration.
        MainRunLoop.perform(inModes: [.common]) { [weak self] in
            guard let self, self.running, self.isEnabled, !self.hasPendingModeChange,
                  self.suppressionDepth == 0, !self.isEnforcing else { return }
            if self.pendingAdopt {
                self.enforcementDeferred = false
                self.pendingCapture = false
                self.captureAfterSettle = false
                self.enforceTimer.cancel()
                self.scheduleCapture(after: 1.0, kind: .adopt) { [weak self] in
                    self?.adoptCurrentConfiguration()
                }
            } else if self.pendingCapture {
                self.pendingCapture = false
                self.enforcementDeferred = false
                self.captureAfterSettle = false
                self.enforceTimer.cancel()
                self.scheduleCapture(after: 1.0, kind: .layout) { [weak self] in
                    self?.capture(reason: "after resolution confirmation")
                }
            } else if self.enforcementDeferred {
                self.enforcementDeferred = false
                self.cancelCapture()
                let now = Date()
                let delay = max(
                    3.0,
                    self.ownChangeUntil.timeIntervalSince(now) + 0.2,
                    self.userChangeUntil.timeIntervalSince(now) + 0.2,
                    self.settleUntil.timeIntervalSince(now) + 0.2
                )
                self.enforceTimer.schedule(after: delay) { [weak self] in
                    self?.enforce(reason: "after resolution confirmation")
                }
            } else if self.captureAfterSettle {
                self.captureAfterSettle = false
                self.scheduleCapture(after: 1.0, kind: .property) { [weak self] in
                    self?.capture(reason: "after resolution confirmation")
                }
            }
        }
    }

    /// Called when `AppState.unconfirmedModeKeys` changes. Schedules a catch-up enforcement for displays whose
    /// per-display properties were skipped by `enforceDisplayProperties` while an unconfirmed-mode record was active.
    /// Decides one `.common` run-loop turn later so a synchronous `didChangeConfiguration(.property)` (Keep or
    /// permanent `setMode`) updates `propertyChangeUntil` first and is not interrupted by catch-up enforcement.
    func unconfirmedModeKeysChanged(_ keys: Set<DisplayKey>) {
        guard running else { return }
        let cleared = deferredUnconfirmedKeys.subtracting(keys)
        guard !cleared.isEmpty else { return }
        deferredUnconfirmedKeys.formIntersection(keys)
        guard isEnabled else { return }
        MainRunLoop.perform(inModes: [.common]) { [weak self] in
            guard let self, self.running, self.isEnabled else { return }
            if Date() < self.propertyChangeUntil { return }
            if self.pendingAdopt { return }
            if self.suppressionDepth > 0 {
                self.enforcementDeferred = true
                self.enforceTimer.cancel()
                return
            }
            if self.hasPendingModeChange {
                if !self.pendingCapture { self.enforcementDeferred = true }
                self.enforceTimer.cancel()
                return
            }
            self.scheduleEnforce(after: 1.5, reason: "after unconfirmed mode recovery")
        }
    }

    func settingsChanged(from old: ProtectionSettings, to new: ProtectionSettings) {
        guard running else { return }
        if new.enabled && !old.enabled {
            Log.info(automationLog, "Configuration protection enabled — protecting the current configuration")
            DispatchQueue.main.async { [weak self] in self?.adoptCurrentConfiguration() }
        } else if !new.enabled && old.enabled {
            Log.info(automationLog, "Configuration protection disabled")
            launchTimer.cancel()
            enforceTimer.cancel()
            cancelCapture()
            hiDPIWatchTimer.cancel()
            cancelEnforcement()
            enforcementDeferred = false
            pendingCapture = false
            captureAfterSettle = false
            pendingAdopt = false
            deferredUnconfirmedKeys.removeAll()
        }
    }

    // MARK: Suppression (presets / automation rules)

    var isSuppressed: Bool { suppressionDepth > 0 || isEnforcing || Date() < ownChangeUntil }

    func beginSuppression() {
        suppressionDepth += 1
        if launchTimer.isScheduled || enforceTimer.isScheduled || enforcement != nil {
            enforcementDeferred = true
        }
        launchTimer.cancel()
        enforceTimer.cancel()
        cancelEnforcement()
        deferQueuedCapture()
    }

    /// Ends a suppression. Once the outermost suppression finishes (and no mode waits for confirmation), resumes in
    /// priority order: `pendingAdopt` (protection enabled while suppressed), `pendingCapture` (deliberate layout
    /// change), real deferred enforcement (wake, display change, or paused launch/enforcement), `captureAfterSettle`
    /// (confirmed resolution or rotation whose settled origins should be captured), and finally `verify` (a completed
    /// run that changed neither layout nor properties still verifies the settled configuration).
    func endSuppression(verify: Bool) {
        suppressionDepth = max(0, suppressionDepth - 1)
        extendOwnChangeWindow(3)
        guard suppressionDepth == 0, running else { return }
        let capture = pendingCapture
        let deferred = enforcementDeferred
        pendingCapture = false
        enforcementDeferred = false
        guard isEnabled else {
            captureAfterSettle = false
            pendingAdopt = false
            return
        }
        if hasPendingModeChange {
            pendingCapture = capture
            if !capture && deferred { enforcementDeferred = true }
            return
        }
        if pendingAdopt {
            captureAfterSettle = false
            enforceTimer.cancel()
            scheduleCapture(after: 1.0, kind: .adopt) { [weak self] in self?.adoptCurrentConfiguration() }
        } else if capture {
            captureAfterSettle = false
            scheduleCapture(after: 1.0, kind: .layout) { [weak self] in self?.capture(reason: "automation change") }
        } else if deferred {
            // After the own-change window (and any property/settle window), so the check sees the settled result.
            scheduleEnforce(after: 3.2, reason: "after automation")
        } else if captureAfterSettle {
            captureAfterSettle = false
            scheduleCapture(after: 1.0, kind: .property) { [weak self] in self?.capture(reason: "automation change") }
        } else if verify {
            scheduleEnforce(after: 3.2, reason: "after automation")
        }
    }

    private func extendOwnChangeWindow(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        if until > ownChangeUntil { ownChangeUntil = until }
    }

    /// Schedules a capture on `captureTimer`. While `pendingAdopt` is set, non-`.adopt` captures never replace an
    /// `.adopt` timer (and ensure `.adopt` is armed if ready) so stale pre-disable targets are not preserved.
    /// Every capture kind (including `.adopt`) defers by 0.5 s while an active HiDPI setup is in progress
    /// (`Displays.hiDPISetupPending && checkHiDPIActivity()`), keeping `scheduledCapture` intact so suppression,
    /// system-event cancellation and `.property` → `captureAfterSettle` hand-off still see it.
    private func scheduleCapture(after seconds: TimeInterval, kind: ScheduledCapture, _ block: @escaping () -> Void) {
        if pendingAdopt, kind != .adopt {
            ensureAdoptScheduled()
            return
        }
        scheduledCapture = kind
        captureTimer.schedule(after: seconds) { [weak self] in
            guard let self, self.running, self.isEnabled else { return }
            self.scheduledCapture = nil
            if Displays.hiDPISetupPending && self.checkHiDPIActivity() {
                self.scheduleCapture(after: 0.5, kind: kind, block)
                return
            }
            block()
        }
    }

    /// Self-heals a latched `pendingAdopt` by arming the `.adopt` timer whenever protection is ready to adopt and
    /// no `.adopt` capture is currently scheduled.
    private func ensureAdoptScheduled() {
        guard pendingAdopt, running, isEnabled, !hasPendingModeChange, suppressionDepth == 0 else { return }
        guard !captureTimer.isScheduled || scheduledCapture != .adopt else { return }
        scheduleCapture(after: 1.0, kind: .adopt) { [weak self] in self?.adoptCurrentConfiguration() }
    }

    private func cancelCapture() {
        captureTimer.cancel()
        scheduledCapture = nil
    }

    /// Keys of displays in `displays` whose ID is currently an active HiDPI helper (`Displays.helperIDs`).
    private func currentHelperKeys(in displays: [DisplayInfo]) -> Set<DisplayKey> {
        let helperIDs = Displays.helperIDs
        guard !helperIDs.isEmpty else { return [] }
        return Set(displays.compactMap { helperIDs.contains($0.id) ? $0.key : nil })
    }

    /// True when `change` adds or removes at least one display that is not a known HiDPI helper. Unions active
    /// helper keys (`Displays.helperIDs` matched in `change.current` and `AppState.shared.displays`) into
    /// `knownHelperKeys` without pruning (pruning happens once at the end of `displaysChanged(_:)`).
    private func hasNonHelperTopologyChange(_ change: DisplayChange) -> Bool {
        knownHelperKeys.formUnion(currentHelperKeys(in: change.current))
        knownHelperKeys.formUnion(currentHelperKeys(in: AppState.shared.displays))
        return change.added.contains { !knownHelperKeys.contains($0.key) }
            || change.removed.contains { !knownHelperKeys.contains($0.key) }
    }

    /// Drops a queued `.layout` or `.property` capture before a non-helper display-set change or system wake
    /// (including before rules call `beginSuppression()`), so a pre-event capture never overwrites the new or woken
    /// topology. When `change` is provided, HiDPI helper-only additions and removals are ignored (without pruning
    /// `knownHelperKeys`, so `displaysChanged(_:)` sees the same set). Keeps `.adopt` because `pendingAdopt` stays
    /// armed until `adoptCurrentConfiguration()` runs.
    func cancelQueuedCaptureForSystemEvent(for change: DisplayChange? = nil) {
        if let change, !hasNonHelperTopologyChange(change) { return }
        if captureTimer.isScheduled, scheduledCapture != .adopt {
            cancelCapture()
        }
    }

    /// Promotes a queued `captureTimer` into its deferred flag before cancelling it (when entering suppression or
    /// while a tentative mode waits for confirmation): `.layout` → `pendingCapture`, `.property` →
    /// `captureAfterSettle`, `.adopt` keeps `pendingAdopt` armed.
    private func deferQueuedCapture() {
        if captureTimer.isScheduled {
            switch scheduledCapture {
            case .layout:
                if isEnabled { pendingCapture = true }
            case .property:
                if isEnabled { captureAfterSettle = true }
            case .adopt, nil:
                break
            }
        }
        cancelCapture()
    }

    /// Schedules enforcement at least `minimumDelay` from `now`, postponing past any active settle window.
    /// A queued `.property` origin capture yields to enforcement and runs after the pass completes instead.
    private func scheduleEnforce(after minimumDelay: TimeInterval, reason: String, now: Date = Date()) {
        if captureTimer.isScheduled, scheduledCapture == .property {
            cancelCapture()
            captureAfterSettle = true
        }
        let waitUntil = max(ownChangeUntil, max(userChangeUntil, settleUntil))
        let delay = max(minimumDelay, waitUntil.timeIntervalSince(now) + 0.2)
        enforceTimer.schedule(after: delay) { [weak self] in self?.enforce(reason: reason) }
    }

    // MARK: HiDPI setups

    /// Tracks HiDPI setups of the virtual screen service. Returns true while protection should stay out of the
    /// way: a setup is running (for at most `hiDPIMaxWait` seconds) or finished less than `hiDPIGrace` seconds ago.
    @discardableResult
    private func checkHiDPIActivity() -> Bool {
        let now = Date()
        if Displays.hiDPISetupPending {
            let since = hiDPIBusySince ?? now
            hiDPIBusySince = since
            if now.timeIntervalSince(since) < Self.hiDPIMaxWait {
                hiDPIBusyUntil = now.addingTimeInterval(Self.hiDPIGrace)
            }
        } else {
            hiDPIBusySince = nil
        }
        let busy = now < hiDPIBusyUntil
        if busy, !hiDPIWatchTimer.isScheduled {
            hiDPIWatchTimer.schedule(after: 0.25) { [weak self] in self?.hiDPIWatchTick() }
        }
        return busy
    }

    private func hiDPIWatchTick() {
        // Still busy: checkHiDPIActivity re-armed the watch.
        guard running, isEnabled, !checkHiDPIActivity() else { return }
        // A preset or rule records / verifies its own result when it ends.
        guard suppressionDepth == 0, !isEnforcing else { return }
        if pendingAdopt {
            enforceTimer.cancel()
            ensureAdoptScheduled()
            return
        }
        let isSystemEvent = Date().timeIntervalSince(lastSystemEventAt) < Self.systemEventWindow
        if hasPendingModeChange {
            if isSystemEvent {
                enforcementDeferred = true
                pendingCapture = false
            } else {
                pendingCapture = true
                enforcementDeferred = false
                captureAfterSettle = false
            }
            enforceTimer.cancel()
            return
        }
        if isSystemEvent {
            // Automatic setup after a connection, wake or launch: check the configuration now that it is final.
            enforce(reason: "after HiDPI setup")
        } else {
            // The user switched HiDPI mirroring: the resulting layout is the protected one.
            captureAfterSettle = false
            capture(reason: "HiDPI change")
        }
    }

    // MARK: Capture

    /// Signature of the current display set (physical keys, HiDPI helpers excluded).
    private func signature(_ keys: [DisplayKey]) -> String {
        keys.map(\.rawValue).sorted().joined(separator: "|")
    }

    private func currentKeys() -> [DisplayKey] {
        let helpers = Displays.helperIDs
        return AppState.shared.displays.filter { !helpers.contains($0.id) }.map(\.key)
    }

    private func currentLayout() -> ProtectedLayout? {
        let keys = currentKeys()
        guard !keys.isEmpty else { return nil }
        return data.layouts[signature(keys)]
    }

    /// Records main display, arrangement and mirroring of the current display set.
    func capture(reason: String) {
        guard running, isEnabled, !hasPendingModeChange, suppressionDepth == 0 else { return }
        let state = AppState.shared
        guard !state.displays.isEmpty else { return }
        let helpers = Displays.helperIDs
        var layout = ProtectedLayout()
        for info in state.displays where !helpers.contains(info.id) {
            layout.displays.append(info.key)
            if let helperID = state.hiDPIMirrors[info.id], let helper = state.display(helperID) {
                layout.origins[info.key] = PointSpec(helper.bounds.origin)
            } else if let master = info.mirrorMaster {
                let masterPhysical = Displays.physical(for: master)
                if let masterInfo = state.display(masterPhysical) { layout.mirrors[info.key] = masterInfo.key }
            } else {
                layout.origins[info.key] = PointSpec(info.bounds.origin)
            }
        }
        layout.mainDisplay = Displays.mainPhysicalKey
        layout.capturedAt = Date()
        let sig = signature(layout.displays)
        guard data.layouts[sig].map({ !sameArrangement($0, layout) }) ?? true else { return }
        data.layouts[sig] = layout
        if data.layouts.count > Self.maxStoredLayouts {
            let oldest = data.layouts.sorted { $0.value.capturedAt < $1.value.capturedAt }
                .prefix(data.layouts.count - Self.maxStoredLayouts)
            oldest.forEach { data.layouts[$0.key] = nil }
        }
        store.save(data)
        Log.debug(automationLog, "Protection: captured layout (\(reason)) for \(layout.displays.count) display(s), main \(layout.mainDisplay.map { Displays.name(forKey: $0) } ?? "none")")
    }

    private func sameArrangement(_ a: ProtectedLayout, _ b: ProtectedLayout) -> Bool {
        a.mainDisplay == b.mainDisplay && a.origins == b.origins && a.mirrors == b.mirrors && Set(a.displays) == Set(b.displays)
    }

    /// When protection is switched on, the CURRENT configuration becomes the protected one: per-display
    /// targets (normally written by the display service on user changes) are aligned with the current state,
    /// and the arrangement is captured. While any mode is waiting for confirmation, automation is running, or a
    /// HiDPI setup is in progress, adoption waits until that finishes so neither an unconfirmed mode's properties
    /// nor intermediate origins are recorded. A display with an active unconfirmed-mode record
    /// (AppState.unconfirmedModeKeys) is skipped completely so its protected mode, rotation, HDR and color profile
    /// are all left untouched. A hidden or unusual mode is only kept when it was protected already (see adoptable).
    private func adoptCurrentConfiguration() {
        guard running, isEnabled, Displays.servicesReady else { return }
        if hasPendingModeChange || suppressionDepth > 0 {
            pendingAdopt = true
            return
        }
        if Displays.hiDPISetupPending && checkHiDPIActivity() {
            pendingAdopt = true
            enforceTimer.cancel()
            scheduleCapture(after: 0.5, kind: .adopt) { [weak self] in self?.adoptCurrentConfiguration() }
            return
        }
        pendingAdopt = false
        let state = AppState.shared
        let helpers = Displays.helperIDs
        lastModeEnforcement.removeAll()
        SettingsStore.shared.update { s in
            for info in state.displays where !info.isAsleep {
                // Still in (or being restored from) a risky mode that was never confirmed: leave all per-display
                // targets untouched instead of adopting the unconfirmed state.
                if state.unconfirmedModeKeys.contains(info.key) { continue }
                var ds = s.displays[info.key] ?? DisplaySettings()
                let isHelper = helpers.contains(info.id)
                if state.hiDPIMirrors[info.id] == nil, let mode = Services.display.currentMode(for: info.id) {
                    ds.protectedMode = adoptable(mode.spec, isRisky: isUnsafe(mode, on: info), on: info, protected: ds.protectedMode)
                }
                if !isHelper && info.kind != .virtual {
                    ds.protectedRotation = info.rotation
                    if info.supportsHDR { ds.protectedHDR = info.isHDREnabled }
                    // Keep "system default profile" unmanaged; align an Ekran-chosen profile with the current one.
                    if ds.colorProfilePath != nil, let current = Services.color.currentProfile(for: info.id)?.path {
                        ds.colorProfilePath = current
                    }
                }
                s.displays[info.key] = ds
            }
        }
        capture(reason: "protection enabled")
    }

    // MARK: Enforcement

    private final class Pass {
        var restored: [String] = []
        var failed: [String] = []
        var touched = Set<DisplayKey>()
        var changed = false
    }

    private func cancelEnforcement() {
        if enforcementPass?.changed == true { extendOwnChangeWindow(3) }
        enforcement?.cancel()
        enforcement = nil
        enforcementPass = nil
        isEnforcing = false
    }

    /// Checks every protected aspect and restores what differs (as a step chain with settle delays).
    func enforce(reason: String) {
        guard running, isEnabled, Displays.servicesReady else { return }
        if suppressionDepth > 0 {
            enforcementDeferred = true
            enforceTimer.cancel()
            return
        }
        if hasPendingModeChange {
            enforcementDeferred = true
            pendingCapture = false
            enforceTimer.cancel()
            return
        }
        if pendingAdopt {
            enforceTimer.cancel()
            ensureAdoptScheduled()
            return
        }
        if isEnforcing {
            enforceTimer.schedule(after: 1.0) { [weak self] in self?.enforce(reason: reason) }
            return
        }
        let now = Date()
        // A deliberate layout change supersedes an earlier enforcement.
        guard now >= layoutChangeUntil else { return }
        let waitUntil = max(ownChangeUntil, max(propertyChangeUntil, settleUntil))
        if now < waitUntil {
            let resumeAt = waitUntil.addingTimeInterval(0.2)
            Log.debug(automationLog, "Protection: postponing enforcement (\(reason)) until Ekran's change settles")
            if enforceTimer.isScheduled {
                enforceTimer.postpone(until: resumeAt)
            } else {
                enforceTimer.schedule(after: resumeAt.timeIntervalSince(now)) { [weak self] in
                    self?.enforce(reason: reason)
                }
            }
            return
        }
        if checkHiDPIActivity() {
            // Decided when the setup is over (see hiDPIWatchTick).
            Log.debug(automationLog, "Protection: waiting for HiDPI mirroring to be set up (\(reason))")
            return
        }
        let options = settings
        let pass = Pass()
        let sequence = ActionSequence(name: "Configuration protection (\(reason))")
        isEnforcing = true
        enforcement = sequence
        enforcementPass = pass

        sequence.then("display properties") { [weak self] in
            guard let self else { return 0 }
            return self.enforceDisplayProperties(options, pass) ? 1.5 : 0
        }
        if options.protectMirroring {
            sequence.then("mirroring") { [weak self] in
                guard let self else { return 0 }
                return self.enforceMirroring(pass) ? 1.5 : 0
            }
        }
        if options.protectMainDisplay {
            sequence.then("main display") { [weak self] in
                guard let self else { return 0 }
                return self.enforceMainDisplay(pass) ? 1.0 : 0
            }
        }
        if options.protectArrangement {
            sequence.then("arrangement") { [weak self] in
                guard let self else { return 0 }
                return self.enforceArrangement(pass) ? 0.5 : 0
            }
        }
        sequence.start { [weak self] cancelled in
            guard let self else { return }
            let wasCurrent = self.enforcement === sequence
            if wasCurrent {
                self.enforcement = nil
                self.enforcementPass = nil
                self.isEnforcing = false
                if pass.changed { self.extendOwnChangeWindow(3) }
            }
            if !pass.restored.isEmpty {
                Log.info(automationLog, "Protection (\(reason)) restored: \(pass.restored.joined(separator: "; "))")
            } else if !cancelled {
                Log.debug(automationLog, "Protection (\(reason)): configuration intact")
            }
            if !pass.failed.isEmpty {
                Log.error(automationLog, "Protection (\(reason)) could not restore: \(pass.failed.joined(separator: "; "))")
            }
            // A confirmed property change waiting for enforcement to settle, or a display set seen for the
            // first time: record the settled arrangement once this pass finishes.
            if wasCurrent, !cancelled, self.running, self.isEnabled, !self.hasPendingModeChange,
               self.suppressionDepth == 0, !self.enforceTimer.isScheduled, !self.pendingAdopt {
                if self.captureAfterSettle {
                    self.captureAfterSettle = false
                    self.scheduleCapture(after: pass.changed ? 2.0 : 0.5, kind: .property) { [weak self] in
                        self?.capture(reason: "after configuration change")
                    }
                } else if self.currentLayout() == nil {
                    self.scheduleCapture(after: pass.changed ? 2.0 : 0.2, kind: .property) { [weak self] in
                        self?.capture(reason: "new display set")
                    }
                }
            }
        }
    }

    /// Rate-limits enforcement per display. Returns false (and logs) when the display hit the limit.
    private func allow(_ key: DisplayKey, _ pass: Pass) -> Bool {
        if pass.touched.contains(key) { return true }
        guard limiter.allows(key) else {
            Log.warning(automationLog, "Protection: giving up on \(Displays.name(forKey: key)) for now (3 attempts in the last minute)")
            return false
        }
        limiter.record(key)
        pass.touched.insert(key)
        return true
    }

    private func run(_ what: String, on name: String, key: DisplayKey, _ pass: Pass, _ action: () throws -> Void) {
        do {
            try action()
            pass.changed = true
            pass.restored.append("\(what) on \(name)")
        } catch {
            pass.failed.append("\(what) on \(name)")
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            Log.error(automationLog, "Protection: could not restore \(what) on \(name): \(message)")
            let toastKey = "\(key.rawValue)|\(what)"
            if failureToasts.allows(toastKey) {
                failureToasts.record(toastKey)
                AppState.shared.report(error, context: "Configuration protection – \(what) on \(name)")
            }
        }
    }

    /// Resolution, rotation, HDR and color profile from DisplaySettings.
    private func enforceDisplayProperties(_ options: ProtectionSettings, _ pass: Pass) -> Bool {
        let state = AppState.shared
        let helpers = Displays.helperIDs
        let before = pass.restored.count
        for info in state.displays where !info.isAsleep {
            let ds = SettingsStore.shared.displaySettings(for: info.key)
            let isHelper = helpers.contains(info.id)
            let name = isHelper ? Displays.name(Displays.physical(for: info.id)) : Displays.name(info)
            var work: [(String, () throws -> Void)] = []

            // A display whose risky mode waits for Keep / Revert, or whose unconfirmed mode from an earlier session or
            // a failed revert is still being restored (unconfirmed-modes.json), belongs to the display service until
            // that ends: protection leaves its mode, rotation, HDR and color profile alone. Per display, so a record
            // for an offline display never pauses protection of the others.
            let isUnconfirmed = state.pendingModeChanges[info.id] == nil && state.unconfirmedModeKeys.contains(info.key)
            if isUnconfirmed { deferredUnconfirmedKeys.insert(info.key) }
            let isPending = state.pendingModeChanges[info.id] != nil || isUnconfirmed

            // Mode (a HiDPI-mirrored display's mode lives on its helper, which is checked on its own; a mode waiting
            // for the user's confirmation or for unconfirmed-mode recovery is left alone until that is decided).
            if options.protectMode, state.hiDPIMirrors[info.id] == nil, !isPending,
               let spec = ds.protectedMode, let current = Services.display.currentMode(for: info.id), !spec.matches(current),
               let restore = modeRestore(spec, current: current, info: info, name: name, pass) {
                work.append(restore)
            }
            if !isHelper && info.kind != .virtual {
                let id = info.id
                if !isPending, options.protectRotation, let rotation = ds.protectedRotation, rotation != info.rotation {
                    work.append(("rotation \(rotation)°", { try Services.display.setRotation(rotation, for: id) }))
                }
                if !isPending, options.protectHDR, info.supportsHDR, let hdr = ds.protectedHDR, hdr != info.isHDREnabled {
                    work.append(("HDR \(Format.onOff(hdr))", { try Services.display.setHDR(hdr, for: id) }))
                }
                if !isPending, options.protectColorProfile, let path = ds.colorProfilePath,
                   !ProfilePaths.same(Services.color.currentProfile(for: id)?.path, path) {
                    if let profile = ProfilePaths.profile(atPath: path) {
                        work.append(("color profile “\(profile.name)”", { try Services.color.setProfile(profile, for: id) }))
                    } else {
                        Log.warning(automationLog, "Protection: protected color profile \(path) is no longer installed")
                    }
                }
            }
            guard !work.isEmpty, allow(info.key, pass) else { continue }
            for (what, action) in work { run(what, on: name, key: info.key, pass, action) }
        }
        return pass.restored.count > before
    }

    /// The work that restores the protected mode of `info`, or nil when it must not be restored:
    /// - the mode keeps being changed back outside Ekran (again within `modeFightWindow` of the last restore, or the
    ///   display hit the rate limit): the external mode is adopted as the protected one instead of fighting it (a
    ///   hidden or unusual one is not: the display's resolution is then no longer protected until it is changed
    ///   through Ekran);
    /// - the display has no mode that exactly matches the protected one any more;
    /// - every matching mode is hidden or unusual (see isUnsafe). protectedMode can hold such a mode (`set --keep`, a
    ///   kept Keep/Revert panel), but the restore applies permanently (`.never`), without the "Keep this resolution?"
    ///   panel and its automatic revert, so a mode that may leave the display dark is never re-applied.
    private func modeRestore(_ spec: DisplayModeSpec, current: DisplayMode, info: DisplayInfo, name: String,
                             _ pass: Pass) -> (String, () throws -> Void)? {
        let key = info.key
        let recentlyRestored = lastModeEnforcement[key].map { Date().timeIntervalSince($0) < Self.modeFightWindow } ?? false
        let limited = !pass.touched.contains(key) && !limiter.allows(key)
        if recentlyRestored || limited {
            lastModeEnforcement[key] = nil
            if isUnsafe(current, on: info) {
                // Neither adopted (it would be re-applied blindly later) nor fought.
                SettingsStore.shared.updateDisplay(key) { $0.protectedMode = nil }
                noteRiskyMode(current.spec, on: info, "Protection: the resolution of \(name) keeps being changed outside Ekran, "
                                  + "to \(current.spec.label), a hidden or unusual mode; its resolution is no longer protected")
                return nil
            }
            SettingsStore.shared.updateDisplay(key) { $0.protectedMode = current.spec }
            Log.info(automationLog, "Protection: the resolution of \(name) keeps being changed outside Ekran; now protecting "
                         + "\(current.spec.label) instead of \(spec.label)")
            return nil
        }
        let matches = Services.display.modes(for: info.id, includeHidden: true).filter { spec.matches($0) }
        guard !matches.isEmpty else {
            Log.warning(automationLog, "Protection: \(name) no longer offers the protected resolution \(spec.label); not restoring it")
            return nil
        }
        let safe = matches.filter { !isUnsafe($0, on: info) }
        guard let mode = safe.first(where: { $0.isVRR == current.isVRR }) ?? safe.first else {
            noteRiskyMode(spec, on: info, "Protection: not restoring \(spec.label) on \(name): it is a hidden or unusual mode, "
                              + "and a restore would skip the “Keep this resolution?” panel and its automatic revert")
            return nil
        }
        riskyModeNotes[key] = nil
        let id = info.id
        return ("resolution \(spec.label)", { [weak self] in
            try Services.display.setMode(mode, for: id, confirmation: .never)
            self?.lastModeEnforcement[key] = Date()
        })
    }

    /// A hidden mode, or one not usable for the desktop, on a physical display: it may leave the display without a
    /// picture, so protection never applies or adopts it on its own. Ekran's own virtual screens and HiDPI helpers
    /// have no signal to lose.
    private func isUnsafe(_ mode: DisplayMode, on info: DisplayInfo) -> Bool {
        ModeTools.isRisky(mode) && !Displays.isOwnVirtual(info)
    }

    /// The mode to protect when protection takes `spec` over as the current mode of `info`: `spec`, unless it is
    /// hidden or unusual and not protected already. Then nothing is protected, so neither that mode nor an older
    /// protected one (which would be restored over the current one) is applied later.
    private func adoptable(_ spec: DisplayModeSpec, isRisky: Bool, on info: DisplayInfo,
                           protected: DisplayModeSpec?) -> DisplayModeSpec? {
        guard isRisky else { return spec }
        if let protected, protected.width == spec.width, protected.height == spec.height, protected.hiDPI == spec.hiDPI,
           abs((protected.refreshRate ?? 0) - (spec.refreshRate ?? 0)) < 0.6 {
            return protected
        }
        noteRiskyMode(spec, on: info, "Protection: not protecting the resolution of \(Displays.name(info)): "
                          + "\(spec.label) is a hidden or unusual mode")
        return nil
    }

    private func noteRiskyMode(_ spec: DisplayModeSpec, on info: DisplayInfo, _ message: String) {
        guard riskyModeNotes[info.key] != spec else { return }
        riskyModeNotes[info.key] = spec
        Log.warning(automationLog, message)
    }

    private func enforceMirroring(_ pass: Pass) -> Bool {
        guard let layout = currentLayout() else { return false }
        let state = AppState.shared
        let helpers = Displays.helperIDs
        let before = pass.restored.count
        for info in state.displays where !helpers.contains(info.id) && !info.isAsleep {
            // HiDPI mirroring is managed by the virtual screen service.
            if state.hiDPIMirrors[info.id] != nil { continue }
            let currentMasterKey = info.mirrorMaster.flatMap { state.display(Displays.physical(for: $0))?.key }
            let name = Displays.name(info)
            let id = info.id
            if let wantedKey = layout.mirrors[info.key] {
                guard let wanted = state.display(key: wantedKey), currentMasterKey != wantedKey else { continue }
                guard allow(info.key, pass) else { continue }
                let masterID = Displays.arrangementMember(for: wanted.id)
                run("mirroring of \(Displays.name(wanted))", on: name, key: info.key, pass) {
                    try Services.display.mirror(id, of: masterID)
                }
            } else if info.mirrorMaster != nil, layout.displays.contains(info.key) {
                guard allow(info.key, pass) else { continue }
                run("extended desktop (stop mirroring)", on: name, key: info.key, pass) {
                    try Services.display.mirror(id, of: nil)
                }
            }
        }
        return pass.restored.count > before
    }

    private func enforceMainDisplay(_ pass: Pass) -> Bool {
        let state = AppState.shared
        guard let layout = currentLayout(), let mainKey = layout.mainDisplay,
              let target = state.display(key: mainKey), !target.isAsleep, !Displays.isRegularMirror(target)
        else { return false }
        let member = Displays.arrangementMember(for: target.id)
        guard Displays.mainInfo?.id != member, allow(mainKey, pass) else { return false }
        let before = pass.restored.count
        run("main display", on: Displays.name(target), key: mainKey, pass) {
            try Services.display.setMainDisplay(member)
        }
        return pass.restored.count > before
    }

    private func enforceArrangement(_ pass: Pass) -> Bool {
        let state = AppState.shared
        guard let layout = currentLayout() else { return false }
        let helpers = Displays.helperIDs
        // Physical key → (arrangement member ID, current origin).
        var current: [DisplayKey: (id: DisplayID, origin: CGPoint)] = [:]
        for info in state.displays where !helpers.contains(info.id) {
            let memberID = Displays.arrangementMember(for: info.id)
            guard let member = state.display(memberID), member.mirrorMaster == nil else { continue }
            current[info.key] = (memberID, member.bounds.origin)
        }
        let common = layout.origins.keys.filter { current[$0] != nil }
        guard common.count >= 2 else { return false }
        // Keep the current main display where it is; restore everyone's position relative to it.
        guard let anchorKey = Displays.mainPhysicalKey, let anchor = layout.origins[anchorKey], current[anchorKey] != nil
        else { return false }
        var targets: [DisplayID: CGPoint] = [:]
        var moved: [DisplayKey] = []
        for key in common {
            guard let stored = layout.origins[key], let now = current[key] else { continue }
            let target = CGPoint(x: stored.x - anchor.x, y: stored.y - anchor.y)
            targets[now.id] = target
            if abs(now.origin.x - target.x) > 1 || abs(now.origin.y - target.y) > 1 { moved.append(key) }
        }
        guard !moved.isEmpty else { return false }
        for key in moved where !allow(key, pass) { return false }
        let before = pass.restored.count
        let names = moved.map { Displays.name(forKey: $0) }
        run("arrangement", on: Format.list(names), key: anchorKey, pass) {
            try Services.display.setOrigins(targets)
        }
        return pass.restored.count > before
    }
}

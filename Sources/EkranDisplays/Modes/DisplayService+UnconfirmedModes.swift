import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

/// Contents of `unconfirmed-modes.json`: risky display modes that were applied tentatively (or re-applied by
/// `checkKeptMode`) and have not yet been confirmed or successfully reverted.
struct UnconfirmedModesFile: Codable, Equatable {
    var version: Int
    var entries: [DisplayKey: UnconfirmedModeRecord]

    init(version: Int = 1, entries: [DisplayKey: UnconfirmedModeRecord] = [:]) {
        self.version = version
        self.entries = entries
    }
}

/// One display's persisted unconfirmed risky mode. Written synchronously BEFORE the risky switch and cleared
/// synchronously on Keep, successful Revert, or replacement by a permanent Ekran switch. Records never expire by age
/// or login session, because another permanent configuration commit (or `checkKeptMode`) can promote a session-only
/// mode across reboots.
struct UnconfirmedModeRecord: Codable, Equatable {
    /// The unconfirmed risky mode that was applied.
    var applied: DisplayModeSpec
    /// Mode ID of `applied` in `session`. Used ONLY when `session == LoginSession.current`
    /// AND `modeSet.byID[appliedModeID]` still matches `applied` (disambiguates two risky modes
    /// sharing a spec within the same session; ignored across sessions or after ID renumbering).
    var appliedModeID: Int32?
    /// Backing pixel dimensions of `applied` (disambiguates modes sharing point size/HiDPI/refresh).
    var appliedPixelWidth: Int?
    var appliedPixelHeight: Int?
    /// The last confirmed/system mode from before the FIRST unconfirmed switch (nil -> safeFallbackMode).
    var previous: DisplayModeSpec?
    /// Mode ID of `previous` in `session` (same-session fast-path preference during restore).
    var previousModeID: Int32?
    /// Display name at switch time (for logs/toasts).
    var displayName: String
    /// Timestamp of the tentative switch (diagnostic only; NEVER used to expire records).
    var appliedAt: Date
    /// `LoginSession.current` (kern.bootsessionuuid + audit session ID) when written.
    var session: String
    /// True when the switch itself wrote `applied` permanently (`checkKeptMode`).
    var appliedWasPermanent: Bool
    /// When chaining a tentative switch off a permanent unconfirmed switch (`checkKeptMode`), the risky mode that
    /// WindowServer's permanent configuration still holds while `applied` runs for the session only.
    var savedApplied: DisplayModeSpec? = nil
}

/// Main-thread state for recovering persisted unconfirmed risky modes. `init` does no work.
final class UnconfirmedModeChecks {
    var armed = false
    /// Keys already evaluated during their current online awake presence.
    var checked: Set<DisplayKey> = []
    /// Bounded retry timers (in RunLoop.main .common modes) after failed restores.
    var retryTimers: [DisplayKey: Timer] = [:]
    /// Failed restore attempts in the current connection/launch (capped at 3).
    var retryCounts: [DisplayKey: Int] = [:]
    /// Returned displays whose `!previousIsSaved` permanent re-save failed: while the display still uses
    /// `previous`, refresh-time stale-record cleanup preserves `unconfirmed-modes.json` because WindowServer's
    /// permanent configuration may still hold the unconfirmed risky mode.
    var failedResaveWatches: [DisplayKey: PendingModeRegistry.ReturnWatch] = [:]

    init() {}
}

/// Persisted unconfirmed-mode safeguard: protects against crashes, force-quits, power loss, displays that vanished
/// before quit, and failed reverts. Recovery always performs a direct permanent restore of `previous` (never
/// re-entering a 15 s pending panel) and runs strictly before `checkKeptMode`, HiDPI launch attachment, and
/// configuration protection.
extension DisplayService {
    private static let maxUnconfirmedRevertAttempts = 3
    private static let unconfirmedRevertRetryDelay: TimeInterval = 2.0

    // MARK: - Persistence

    /// start(): loads any unconfirmed-mode records left on disk by an earlier run. Never prunes offline displays —
    /// a monitor plugged back in hours or days later is still checked when it appears.
    func loadUnconfirmedModes() {
        dispatchPrecondition(condition: .onQueue(.main))
        let entries = unconfirmedFile.load().entries
        unconfirmedStore.write { $0 = entries }
        AppState.shared.mutate { $0.unconfirmedModeKeys = Set(entries.keys) }
        if !entries.isEmpty {
            let names = entries.values.map(\.displayName).sorted().joined(separator: ", ")
            Log.info(Self.category, "Loaded \(entries.count) unconfirmed resolution record(s) from a previous session (\(names))")
        }
    }

    /// Synchronously persists an unconfirmed risky mode BEFORE the switch runs. Throws without mutating in-memory
    /// recovery state if the safety record cannot be written to disk.
    func saveUnconfirmedMode(_ record: UnconfirmedModeRecord, for key: DisplayKey) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        var next = unconfirmedStore.snapshot
        next[key] = record
        do {
            try unconfirmedFile.saveNowThrowing(UnconfirmedModesFile(entries: next))
        } catch {
            Log.error(Self.category, "Could not save \(unconfirmedFile.url.lastPathComponent) for \(record.displayName): \(error)")
            throw error
        }
        unconfirmedChecks.checked.remove(key)
        unconfirmedChecks.failedResaveWatches[key] = nil
        unconfirmedChecks.retryTimers.removeValue(forKey: key)?.invalidate()
        unconfirmedChecks.retryCounts[key] = 0
        unconfirmedStore.write { $0[key] = record }
        AppState.shared.mutate { $0.unconfirmedModeKeys.insert(key) }
    }

    /// Synchronously removes `key`'s unconfirmed-mode record and cancels any pending retry.
    /// Removes `unconfirmed-modes.json` once no entries remain so clearing still succeeds on a full disk.
    func clearUnconfirmedMode(for key: DisplayKey) {
        dispatchPrecondition(condition: .onQueue(.main))
        unconfirmedChecks.checked.remove(key)
        unconfirmedChecks.failedResaveWatches[key] = nil
        unconfirmedChecks.retryTimers.removeValue(forKey: key)?.invalidate()
        unconfirmedChecks.retryCounts[key] = nil
        let remaining: [DisplayKey: UnconfirmedModeRecord]? = unconfirmedStore.write { store in
            guard store.removeValue(forKey: key) != nil else { return nil }
            return store
        }
        guard let remaining else { return }
        AppState.shared.mutate { $0.unconfirmedModeKeys.remove(key) }
        do {
            if remaining.isEmpty {
                try unconfirmedFile.removeNowThrowing()
            } else {
                try unconfirmedFile.saveNowThrowing(UnconfirmedModesFile(entries: remaining))
            }
        } catch {
            Log.error(Self.category, "Could not update \(unconfirmedFile.url.lastPathComponent) after clearing \(key): \(error)")
            AppState.shared.report(error, context: "Could not clear the unconfirmed resolution safety record")
        }
    }

    /// stop(): disarms recovery checks and invalidates in-session retry timers without clearing persisted records.
    func stopUnconfirmedModeChecks() {
        dispatchPrecondition(condition: .onQueue(.main))
        unconfirmedChecks.armed = false
        for timer in unconfirmedChecks.retryTimers.values { timer.invalidate() }
        unconfirmedChecks.retryTimers.removeAll()
        unconfirmedChecks.failedResaveWatches.removeAll()
    }

    /// Cancels an online retry timer (e.g. before soft-disconnecting a display whose revert failed).
    func cancelUnconfirmedRevertRetry(for key: DisplayKey) {
        dispatchPrecondition(condition: .onQueue(.main))
        unconfirmedChecks.retryTimers.removeValue(forKey: key)?.invalidate()
    }

    func isSoftDisconnected(_ id: DisplayID) -> Bool {
        disconnectedStore.read { $0.contains { $0.id == id } }
    }

    /// Evicts a cached mode set when its public list is empty — and, when `retryMonitorPanel` is true, when
    /// MonitorPanel is available yet the cached set lacks MonitorPanel metadata — so the next `modeSet(for:)`
    /// queries CoreGraphics and MonitorPanel fresh (outside `EKMPBeginEnumeration`).
    func evictEmptyModeSet(for id: DisplayID, retryMonitorPanel: Bool = false) {
        let monitorPanelAvailable = retryMonitorPanel && EKMonitorPanelAvailable()
        modeStore.write { store in
            let isEmpty = store.sets[id]?.sortedPublic.isEmpty ?? true
            let missingMonitorPanel = monitorPanelAvailable
                && (store.unknownToMonitorPanel.contains(id) || !(store.sets[id]?.hasMonitorPanel ?? false))
            guard isEmpty || missingMonitorPanel else { return }
            store.sets[id] = nil
            store.monitorPanelModes[id] = nil
            store.unknownToMonitorPanel.remove(id)
        }
    }

    /// Prefers `displayID` when it is still online with matching `key` before falling back to `display(key:)`.
    func preferredDisplayID(_ displayID: DisplayID, for key: DisplayKey) -> DisplayID {
        if Self.isOnline(displayID), self.key(for: displayID) == key { return displayID }
        return display(key: key)?.id ?? displayID
    }

    // MARK: - Startup & hotplug checks

    /// Runs once every service has started: arms both unconfirmed-mode recovery and next-session kept-mode checks,
    /// executing them directly on awake displays (no second MainRunLoop hop) with unconfirmed-mode recovery strictly
    /// ahead of kept-mode checks.
    func armStartupModeChecks() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping else { return }
        guard !unconfirmedChecks.armed || !keptModeChecks.armed else { return }
        unconfirmedChecks.armed = true
        keptModeChecks.armed = true
        unconfirmedChecks.checked.removeAll()
        unconfirmedChecks.failedResaveWatches.removeAll()
        keptModeChecks.checked.removeAll()
        let keys = collectStartupModeCheckKeys(for: displays)
        keys.unconfirmed.forEach { checkUnconfirmedMode($0) }
        keys.kept.forEach { checkKeptMode($0) }
    }

    /// End of every refresh: resets retry/check state for removed displays, clears stale checked unconfirmed records
    /// whose display moved away outside Ekran, and schedules unconfirmed-mode recovery strictly ahead of kept-mode
    /// checks for newly seen awake displays (on the main run loop in `.common` modes).
    func scheduleStartupModeChecks(for infos: [DisplayInfo], removed: [DisplayInfo] = []) {
        dispatchPrecondition(condition: .onQueue(.main))
        for info in removed {
            unconfirmedChecks.checked.remove(info.key)
            unconfirmedChecks.failedResaveWatches[info.key] = nil
            unconfirmedChecks.retryTimers.removeValue(forKey: info.key)?.invalidate()
            unconfirmedChecks.retryCounts[info.key] = nil
        }
        guard unconfirmedChecks.armed || keptModeChecks.armed else { return }

        if isRunning, !isStopping, unconfirmedChecks.armed {
            clearStaleCheckedUnconfirmedModes(for: infos)
        }

        let keys = collectStartupModeCheckKeys(for: infos)
        guard !keys.unconfirmed.isEmpty || !keys.kept.isEmpty else { return }

        MainRunLoop.perform(inModes: [.common]) { [weak self] in
            guard let self else { return }
            keys.unconfirmed.forEach { self.checkUnconfirmedMode($0) }
            keys.kept.forEach { self.checkKeptMode($0) }
        }
    }

    /// Synchronously clears checked unconfirmed-mode records when a display switched away outside Ekran (e.g. via
    /// System Settings after a failed Keep or exhausted revert retries). Preserves records when mode metadata is
    /// incomplete or when a `!previousIsSaved` return watch's permanent re-save failed and the display still uses
    /// `previous`.
    private func clearStaleCheckedUnconfirmedModes(for infos: [DisplayInfo]) {
        guard !unconfirmedChecks.checked.isEmpty else { return }
        for info in infos {
            let key = info.key
            guard !info.isAsleep,
                  unconfirmedChecks.checked.contains(key),
                  unconfirmedChecks.retryTimers[key] == nil,
                  pendingModes.entries[info.id] == nil,
                  pendingModes.returnWatches[key] == nil,
                  let record = unconfirmedStore.read({ $0[key] }) else { continue }
            guard Self.isOnline(info.id), !isSoftDisconnected(info.id),
                  CGDisplayIsAsleep(info.id) == 0 else { continue }
            let set = modeSet(for: info.id)
            guard !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(info.id) else { continue }
            let current = set.mode(for: cgMode)
            guard !matchesUnconfirmed(current, record: record, on: info.id, in: set) else { continue }
            if let watch = unconfirmedChecks.failedResaveWatches[key],
               Self.isMatchingPrevious(current, watch: watch, in: set) {
                continue
            }
            let label = displayLabel(info.id)
            Log.info(Self.category, "\(label) uses \(current.spec.label) (not the unconfirmed \(record.applied.label)); "
                         + "clearing the unconfirmed-mode record")
            clearUnconfirmedMode(for: key)
        }
    }

    private func collectStartupModeCheckKeys(for infos: [DisplayInfo]) -> (unconfirmed: [DisplayKey], kept: [DisplayKey]) {
        let awake = infos.filter { !$0.isAsleep }
        let unconfirmedKeys: [DisplayKey]
        if unconfirmedChecks.armed {
            unconfirmedKeys = awake.compactMap { info in
                let key = info.key
                guard unconfirmedStore.read({ $0[key] != nil }),
                      pendingModes.entries[info.id] == nil,
                      pendingModes.returnWatches[key] == nil,
                      unconfirmedChecks.retryTimers[key] == nil,
                      unconfirmedChecks.checked.insert(key).inserted else { return nil }
                return key
            }
        } else {
            unconfirmedKeys = []
        }
        let keptKeys: [DisplayKey]
        if keptModeChecks.armed {
            keptKeys = awake.map(\.key).filter { keptModeChecks.checked.insert($0).inserted }
        } else {
            keptKeys = []
        }
        return (unconfirmedKeys, keptKeys)
    }

    private func checkUnconfirmedMode(_ key: DisplayKey) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping, let record = unconfirmedStore.read({ $0[key] }) else { return }
        guard let info = display(key: key), Self.isOnline(info.id), !isSoftDisconnected(info.id),
              !info.isAsleep, CGDisplayIsAsleep(info.id) == 0 else {
            // Offline, soft-disconnected or asleep: keep on disk and re-check on reconnect or wake.
            unconfirmedChecks.checked.remove(key)
            return
        }
        guard pendingModes.entries[info.id] == nil, pendingModes.returnWatches[key] == nil else {
            unconfirmedChecks.checked.remove(key)
            return
        }
        guard unconfirmedChecks.retryTimers[key] == nil else { return }
        // Do NOT skip when HiDPI mirroring is configured: physical panel recovery must run before HiDPI attaches
        // and captures the unconfirmed panel mode.
        evictEmptyModeSet(for: info.id)
        let set = modeSet(for: info.id)
        guard !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(info.id) else {
            // Mode list or current mode transiently unavailable: keep the record and run a bounded retry.
            scheduleUnconfirmedRevertRetry(for: key, displayID: info.id)
            return
        }
        let current = set.mode(for: cgMode)
        guard matchesUnconfirmed(current, record: record, on: info.id, in: set) else {
            let label = displayLabel(info.id)
            Log.info(Self.category, "\(label) uses \(current.spec.label) (not the unconfirmed \(record.applied.label)); "
                         + "clearing the unconfirmed-mode record")
            clearUnconfirmedMode(for: key)
            return
        }
        restoreUnconfirmedRecord(record, current: current, on: info.id, key: key, in: set)
    }

    // MARK: - Recovery & bounded retry

    /// Restores the display permanently to `record.previous` (or a safe fallback), clearing any conflicting
    /// `keptMode` / `protectedMode` and scheduling a bounded retry if the switch fails.
    func restoreUnconfirmedRecord(_ record: UnconfirmedModeRecord, current: DisplayMode,
                                  on id: DisplayID, key: DisplayKey, in modeSet: ModeSet? = nil,
                                  onFailure: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        let label = displayLabel(id)
        let set = modeSet ?? self.modeSet(for: id)
        guard !set.sortedPublic.isEmpty else {
            if let onFailure { onFailure() } else { scheduleUnconfirmedRevertRetry(for: key, displayID: id) }
            return
        }
        // Mutual exclusion with keptMode: prevent a crash mid-checkKeptMode from looping.
        if SettingsStore.shared.settings.displays[key]?.keptMode != nil {
            SettingsStore.shared.updateDisplay(key) { $0.keptMode = nil }
            SettingsStore.shared.saveNow()
        }
        guard let target = resolveRecoveryTarget(for: record, current: current, on: id, in: set) else {
            Log.error(Self.category, "\(label) is still in the unconfirmed \(record.applied.label), "
                          + "but no distinct fallback resolution is available; clearing the unconfirmed-mode record")
            clearUnconfirmedMode(for: key)
            return
        }
        let unconfirmedLabel = record.applied.matches(current)
            ? record.applied.label
            : (record.savedApplied?.label ?? record.applied.label)
        Log.warning(Self.category, "\(label) is still in the unconfirmed \(unconfirmedLabel); restoring \(target.spec.label)")
        let toast = "\(label) was restored to \(target.spec.label) because \(unconfirmedLabel) was never confirmed."
        let restored = restorePreviousMode(of: id, key: key, previous: target, previousSpec: record.previous,
                                           label: label, previousIsSaved: false, reason: "it was never confirmed",
                                           notify: true, toastMessage: toast)
        if restored {
            if let protected = SettingsStore.shared.settings.displays[key]?.protectedMode,
               protected == record.applied || protected == record.savedApplied {
                let replacement: DisplayModeSpec? = needsConfirmation(target, on: id) ? nil : target.spec
                SettingsStore.shared.updateDisplay(key) { $0.protectedMode = replacement }
            }
        } else if Self.isOnline(id), !isSoftDisconnected(id), !isStopping {
            if let onFailure { onFailure() } else { scheduleUnconfirmedRevertRetry(for: key, displayID: id) }
        }
    }

    /// Bounded in-session retry (capped at 3 failed attempts per connection/launch) using a `.common`-mode run-loop
    /// timer so retries still fire during menus and modal dialogs.
    func scheduleUnconfirmedRevertRetry(for key: DisplayKey, displayID id: DisplayID) {
        scheduleBoundedUnconfirmedRetry(
            for: key,
            displayID: id,
            failureDetail: "could not restore the previous resolution"
        ) { service in
            service.retryUnconfirmedRevert(for: key, displayID: id)
        }
    }

    /// Bounded retry for a returned display whose permanent re-save failed or whose mode list was transiently empty.
    /// Re-evaluates `restoreReturnedDisplay` semantics instead of `retryUnconfirmedRevert`, so being back at
    /// `previous` while `!watch.previousIsSaved` retries `saveModePermanently` instead of clearing the record.
    func scheduleReturnedDisplayRetry(for key: DisplayKey, displayID id: DisplayID,
                                      watch: PendingModeRegistry.ReturnWatch) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping, unconfirmedStore.read({ $0[key] != nil }) else { return }
        if !watch.previousIsSaved {
            unconfirmedChecks.failedResaveWatches[key] = watch
        }
        scheduleBoundedUnconfirmedRetry(
            for: key,
            displayID: id,
            failureDetail: "could not finish restoring the returned display"
        ) { service in
            service.retryReturnedDisplayRestore(for: key, displayID: id, watch: watch)
        }
    }

    private func scheduleBoundedUnconfirmedRetry(for key: DisplayKey, displayID id: DisplayID,
                                                 failureDetail: String,
                                                 action: @escaping (DisplayService) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping else { return }
        guard unconfirmedStore.read({ $0[key] != nil }) else { return }
        unconfirmedChecks.checked.insert(key)
        unconfirmedChecks.retryTimers.removeValue(forKey: key)?.invalidate()
        let attempts = (unconfirmedChecks.retryCounts[key] ?? 0) + 1
        unconfirmedChecks.retryCounts[key] = attempts
        guard attempts < Self.maxUnconfirmedRevertAttempts else {
            if attempts == Self.maxUnconfirmedRevertAttempts {
                Log.error(Self.category, "\(displayLabel(id)): \(failureDetail) after "
                              + "\(attempts) attempts; leaving the unconfirmed-mode record for the next reconnect or launch")
            }
            return
        }
        Log.debug(Self.category, "\(displayLabel(id)): retrying unconfirmed-mode restore in "
                      + "\(Int(Self.unconfirmedRevertRetryDelay)) s (attempt \(attempts + 1) of \(Self.maxUnconfirmedRevertAttempts))")
        unconfirmedChecks.retryTimers[key] = MainRunLoop.schedule(after: Self.unconfirmedRevertRetryDelay,
                                                                  inModes: [.common]) { [weak self] in
            guard let self else { return }
            self.unconfirmedChecks.retryTimers[key] = nil
            action(self)
        }
    }

    private func retryUnconfirmedRevert(for key: DisplayKey, displayID: DisplayID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping, let record = unconfirmedStore.read({ $0[key] }) else { return }
        let id = preferredDisplayID(displayID, for: key)
        guard Self.isOnline(id), !isSoftDisconnected(id),
              display(id: id)?.isAsleep != true, CGDisplayIsAsleep(id) == 0 else {
            unconfirmedChecks.checked.remove(key)
            return
        }
        guard pendingModes.entries[id] == nil, pendingModes.returnWatches[key] == nil else { return }
        evictEmptyModeSet(for: id)
        let set = modeSet(for: id)
        guard !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(id) else {
            scheduleUnconfirmedRevertRetry(for: key, displayID: id)
            return
        }
        let current = set.mode(for: cgMode)
        guard matchesUnconfirmed(current, record: record, on: id, in: set) else {
            let label = displayLabel(id)
            Log.info(Self.category, "\(label) now uses \(current.spec.label) (not the unconfirmed \(record.applied.label)); "
                         + "clearing the unconfirmed-mode record")
            clearUnconfirmedMode(for: key)
            return
        }
        restoreUnconfirmedRecord(record, current: current, on: id, key: key, in: set)
    }

    private func retryReturnedDisplayRestore(for key: DisplayKey, displayID: DisplayID,
                                             watch: PendingModeRegistry.ReturnWatch) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, !isStopping, let record = unconfirmedStore.read({ $0[key] }) else { return }
        let id = preferredDisplayID(displayID, for: key)
        guard Self.isOnline(id), !isSoftDisconnected(id),
              display(id: id)?.isAsleep != true, CGDisplayIsAsleep(id) == 0 else {
            if !watch.previousIsSaved, pendingModes.entries[id] == nil {
                pendingModes.returnWatches[key] = watch
            }
            unconfirmedChecks.checked.remove(key)
            return
        }
        guard pendingModes.entries[id] == nil else { return }
        evictEmptyModeSet(for: id, retryMonitorPanel: true)
        let set = modeSet(for: id)
        guard !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(id) else {
            scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
            return
        }
        let current = set.mode(for: cgMode)
        let matchedApplied = matchesAppliedMode(current, applied: watch.applied, on: id, checkModeID: false,
                                                appliedHasMonitorPanel: watch.appliedHasMonitorPanel,
                                                appliedListed: watch.appliedListed, in: set)
        let matchedSaved = watch.savedMode.map {
            matchesAppliedMode(current, applied: $0, on: id, checkModeID: false,
                               appliedHasMonitorPanel: watch.savedModeHasMonitorPanel,
                               appliedListed: watch.savedModeListed, in: set)
        } ?? false
        if matchedApplied || matchedSaved || matchesUnconfirmed(current, record: record, on: id, in: set) {
            restoreUnconfirmedRecord(record, current: current, on: id, key: key, in: set) { [weak self] in
                self?.scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
            }
            return
        }
        if !watch.previousIsSaved, Self.isMatchingPrevious(current, watch: watch, in: set) {
            let saved = restorePreviousMode(of: id, key: key, previous: watch.previous, previousSpec: watch.previousSpec,
                                            label: watch.label, previousIsSaved: false, reason: "it came back", notify: false)
            if !saved, Self.isOnline(id), !isSoftDisconnected(id), !isStopping {
                scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
            }
            return
        }
        let label = displayLabel(id)
        Log.info(Self.category, "\(label) now uses \(current.spec.label) (not the unconfirmed \(record.applied.label)); "
                     + "clearing the unconfirmed-mode record")
        clearUnconfirmedMode(for: key)
    }

    // MARK: - Matching & target resolution

    /// True only when `current` is still the unconfirmed risky mode described by `record` (or a permanently-saved
    /// unconfirmed mode it chained off). Any safe public desktop mode (even one sharing `applied`'s width, height,
    /// HiDPI and refresh) returns false and is never reverted.
    func matchesUnconfirmed(_ current: DisplayMode, record: UnconfirmedModeRecord, on id: DisplayID,
                            in modeSet: ModeSet? = nil) -> Bool {
        guard needsConfirmation(current, on: id) else { return false }
        if matchesAppliedSpec(current, record: record, on: id, in: modeSet) { return true }
        if let saved = record.savedApplied, saved.matches(current) { return true }
        return false
    }

    private func matchesAppliedSpec(_ current: DisplayMode, record: UnconfirmedModeRecord, on id: DisplayID,
                                    in modeSet: ModeSet? = nil) -> Bool {
        guard record.applied.matches(current) else { return false }
        if let pw = record.appliedPixelWidth, current.pixelWidth != pw { return false }
        if let ph = record.appliedPixelHeight, current.pixelHeight != ph { return false }
        if record.session == LoginSession.current,
           let expectedID = record.appliedModeID,
           let listed = (modeSet ?? self.modeSet(for: id)).byID[expectedID],
           needsConfirmation(listed, on: id),
           record.applied.matches(listed),
           record.appliedPixelWidth.map({ listed.pixelWidth == $0 }) ?? true,
           record.appliedPixelHeight.map({ listed.pixelHeight == $0 }) ?? true {
            return current.modeID == expectedID
        }
        return true
    }

    /// Picks a distinct restoration target for `record`, guarding against self-restore loops.
    func resolveRecoveryTarget(for record: UnconfirmedModeRecord, current: DisplayMode,
                               on id: DisplayID, in set: ModeSet) -> DisplayMode? {
        func isValidTarget(_ mode: DisplayMode) -> Bool {
            mode.modeID != current.modeID && !matchesUnconfirmed(mode, record: record, on: id, in: set)
        }

        // Same-session fast path when `previousModeID` is still valid and describes `record.previous`.
        if record.session == LoginSession.current,
           let prevID = record.previousModeID,
           let listed = set.byID[prevID],
           record.previous.map({ $0.matches(listed) }) ?? !needsConfirmation(listed, on: id),
           isValidTarget(listed) {
            return listed
        }
        if let prevSpec = record.previous {
            let safeModes = set.sortedAll.filter { !needsConfirmation($0, on: id) && isValidTarget($0) }
            if let match = prevSpec.bestMatch(in: safeModes) { return match }
            let distinct = set.sortedAll.filter(isValidTarget)
            if let match = prevSpec.bestMatch(in: distinct) { return match }
        }
        if let fallback = set.safeFallbackMode, isValidTarget(fallback) {
            return fallback
        }
        return set.sortedPublic.first { $0.isUsableForDesktopGUI && isValidTarget($0) }
    }
}

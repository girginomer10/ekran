import AppKit
import CoreGraphics
import EkranCore

/// Main-thread state of tentative (unconfirmed) risky mode changes. `init` does no AppKit work.
final class PendingModeRegistry {
    /// What the saved display configuration holds while a change is pending.
    enum SavedMode {
        /// The usual tentative change: the new mode runs for the session only, the saved configuration still holds
        /// `previous`.
        case previous
        /// A kept mode switched to again in a new login session (checkKeptMode): that real switch saved `applied`, so
        /// Keep only ends the countdown, while Revert and the timeout must save `previous` again.
        case applied
        /// A tentative change made while such a change was pending: the saved configuration holds neither mode.
        case neither
    }

    struct Entry {
        var change: PendingModeChange
        /// The mode to restore: the one from before the FIRST unconfirmed change (nil if it was unknown).
        var previous: DisplayMode?
        /// True when `previous` came from `ModeSet.byID` rather than the unlisted `CGDisplayMode` fallback.
        var previousListed: Bool = true
        var applied: DisplayMode
        /// True when `applied`'s metadata (including `isVRR`) came from MonitorPanel.
        var appliedHasMonitorPanel: Bool
        /// True when `applied` was listed in `ModeSet.byID` at switch time.
        var appliedListed: Bool = true
        var appliedAt: Date
        var label: String
        var saved: SavedMode
        /// Permanently-saved risky mode when WindowServer's saved configuration still holds an unconfirmed risky mode
        /// (`saved == .applied`, or `.neither` after chaining off `.applied` / a permanent unconfirmed record).
        var savedMode: DisplayMode? = nil
        /// True when `savedMode`'s metadata (including `isVRR`) came from MonitorPanel.
        var savedModeHasMonitorPanel: Bool = false
        /// True when `savedMode` was listed in `ModeSet.byID` when captured.
        var savedModeListed: Bool = true
    }

    /// A display that disappeared while its change was pending (e.g. a monitor that drops its hot-plug signal when it
    /// cannot sync). If it comes back still in the unconfirmed mode, the previous mode is restored. Watches do not
    /// expire: one is dropped when its display returns, when a new change starts for it, or when Ekran quits.
    struct ReturnWatch {
        var previous: DisplayMode?
        var previousSpec: DisplayModeSpec?
        /// True when `previous` came from `ModeSet.byID` rather than the unlisted `CGDisplayMode` fallback.
        var previousListed: Bool = true
        var applied: DisplayMode
        /// True when `applied`'s metadata (including `isVRR`) came from MonitorPanel.
        var appliedHasMonitorPanel: Bool
        /// True when `applied` was listed in `ModeSet.byID` at switch time.
        var appliedListed: Bool = true
        var label: String
        /// False when the saved configuration may hold another mode than `previous` (see SavedMode).
        var previousIsSaved: Bool
        /// Permanently-saved risky mode if WindowServer's saved configuration still holds one (see Entry.savedMode).
        var savedMode: DisplayMode? = nil
        /// True when `savedMode`'s metadata (including `isVRR`) came from MonitorPanel.
        var savedModeHasMonitorPanel: Bool = false
        /// True when `savedMode` was listed in `ModeSet.byID` when captured.
        var savedModeListed: Bool = true
    }

    var entries: [DisplayID: Entry] = [:]
    var returnWatches: [DisplayKey: ReturnWatch] = [:]
    /// The countdown (a run-loop timer in the common modes, see startPendingTimer).
    var timer: Timer?
    let panels = ModeConfirmationPanels()

    init() {}
}

/// Tentative modes (see DisplayServicing.setMode): a risky mode applied with `.automatic` runs for the session only
/// until the user keeps it. The service owns the safety net — the countdown, the floating panel and the revert — so
/// it works whichever UI, hotkey, rule or command applied the mode, and whatever happens to that UI afterwards.
extension DisplayService {
    /// After a tentative switch, a different current mode counts as "changed elsewhere" only after this long.
    private static let pendingSettleTime: TimeInterval = 2

    public func confirmPendingMode(for id: DisplayID) {
        MainThread.sync { confirmPendingOnMain(id) }
    }

    public func revertPendingMode(for id: DisplayID) {
        MainThread.sync { _ = revertPendingOnMain(id, timedOut: false) }
    }

    // MARK: - Main thread

    /// Publishes a tentative change of `id` (or updates the pending one) and shows its confirmation panel.
    /// `appliedIsSaved`: the change re-applied a kept mode with a real (saved) switch (SavedMode.applied).
    /// `priorSavedMode` / `hasPermanentSaved`: a permanently-saved unconfirmed mode carried over from a prior record.
    func beginPendingChange(for id: DisplayID, key: DisplayKey, label: String, previous: DisplayMode?,
                            previousListed: Bool = true, applied: DisplayMode,
                            appliedHasMonitorPanel: Bool, appliedListed: Bool = true,
                            appliedIsSaved: Bool = false, savedMode priorSavedMode: DisplayMode? = nil,
                            savedModeHasMonitorPanel priorSavedModeHasMonitorPanel: Bool = false,
                            savedModeListed priorSavedModeListed: Bool = true,
                            hasPermanentSaved: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = Date()
        let deadline = now.addingTimeInterval(ModeConfirmation.timeout)
        let existing = pendingModes.entries[id]
        let saved: PendingModeRegistry.SavedMode
        let resolvedSavedMode: DisplayMode?
        let resolvedSavedModeHasMonitorPanel: Bool
        let resolvedSavedModeListed: Bool
        if appliedIsSaved {
            saved = .applied
            resolvedSavedMode = applied
            resolvedSavedModeHasMonitorPanel = appliedHasMonitorPanel
            resolvedSavedModeListed = appliedListed
        } else if let existing, existing.saved != .previous {
            saved = .neither
            if existing.saved == .applied {
                resolvedSavedMode = existing.applied
                resolvedSavedModeHasMonitorPanel = existing.appliedHasMonitorPanel
                resolvedSavedModeListed = existing.appliedListed
            } else {
                resolvedSavedMode = existing.savedMode
                resolvedSavedModeHasMonitorPanel = existing.savedModeHasMonitorPanel
                resolvedSavedModeListed = existing.savedModeListed
            }
        } else if priorSavedMode != nil || hasPermanentSaved {
            saved = .neither
            resolvedSavedMode = priorSavedMode
            resolvedSavedModeHasMonitorPanel = priorSavedModeHasMonitorPanel
            resolvedSavedModeListed = priorSavedModeListed
        } else {
            saved = .previous
            resolvedSavedMode = nil
            resolvedSavedModeHasMonitorPanel = false
            resolvedSavedModeListed = false
        }
        let change = PendingModeChange(id: existing?.change.id ?? UUID(), displayID: id, displayKey: key,
                                       previous: previous?.spec, applied: applied.spec, deadline: deadline)
        pendingModes.entries[id] = PendingModeRegistry.Entry(
            change: change, previous: previous, previousListed: previousListed,
            applied: applied, appliedHasMonitorPanel: appliedHasMonitorPanel, appliedListed: appliedListed,
            appliedAt: now, label: label, saved: saved, savedMode: resolvedSavedMode,
            savedModeHasMonitorPanel: resolvedSavedModeHasMonitorPanel, savedModeListed: resolvedSavedModeListed
        )
        pendingModes.returnWatches[key] = nil
        AppState.shared.mutate { $0.pendingModeChanges[id] = change }
        pendingModes.panels.show(for: id, mode: Self.describe(applied), display: label, deadline: deadline,
                                 onKeep: { [weak self] in self?.confirmPendingMode(for: id) },
                                 onRevert: { [weak self] in self?.revertPendingMode(for: id) })
        startPendingTimer()
    }

    /// Forgets the pending change of `id` (no mode switch): unpublishes it and closes its panel.
    func endPendingChange(for id: DisplayID, reason: String? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard pendingModes.entries.removeValue(forKey: id) != nil else { return }
        if let reason { Log.info(Self.category, reason) }
        AppState.shared.mutate { $0.pendingModeChanges[id] = nil }
        pendingModes.panels.close(for: id)
        if pendingModes.entries.isEmpty { stopPendingTimer() }
    }

    /// "Keep": saves the tentative mode permanently and makes it the protected mode. A kept risky mode is also recorded
    /// for the next login session (DisplaySettings.keptMode): the save commits the mode that is already current, and
    /// macOS may not store a permanent configuration that changes nothing (see checkKeptMode).
    func confirmPendingOnMain(_ id: DisplayID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let entry = pendingModes.entries[id] else { return }
        endPendingChange(for: id)
        guard Self.isOnline(id) else {
            Log.warning(Self.category, "\(entry.label) is no longer connected; \(entry.applied.spec.label) was not kept")
            if !isStopping { watchForReturn(entry) }
            return
        }
        let target = resolve(entry.applied, in: modeSet(for: id)) ?? entry.applied
        do {
            if entry.saved == .applied, Self.currentModeNumber(id) == target.modeID {
                // Switched to again at login with a real switch, which saved it.
                clearUnconfirmedMode(for: entry.change.displayKey)
                Log.info(Self.category, "\(entry.label): kept \(target.spec.label) (saved when it was switched to again)")
                didChangeConfiguration(id, kind: .property) { settings in
                    settings.protectedMode = target.spec
                    settings.keptMode = nil
                }
            } else {
                try saveModePermanently(target, on: id, label: entry.label)
                clearUnconfirmedMode(for: entry.change.displayKey)
                Log.info(Self.category, "\(entry.label): kept \(target.spec.label)")
                let keptPrevious = entry.saved == .neither ? (entry.savedMode?.spec ?? entry.change.previous) : entry.change.previous
                let record = needsConfirmation(target, on: id) && keptPrevious?.matches(target) != true
                    ? KeptModeRecord(applied: target.spec, previous: keptPrevious) : nil
                didChangeConfiguration(id, kind: .property) { settings in
                    settings.protectedMode = target.spec
                    settings.keptMode = record
                }
            }
            refreshAfterChange("mode kept")
        } catch {
            if unconfirmedStore.read({ $0[entry.change.displayKey] != nil }) {
                // Keep the chosen mode for this session instead of auto-reverting on the next refresh; the record
                // stays for the next launch/reconnect and clears on refresh if the user switches away outside Ekran.
                unconfirmedChecks.checked.insert(entry.change.displayKey)
            }
            AppState.shared.report(error, context: "Could not keep the resolution of \(entry.label)")
        }
    }

    /// "Revert", the countdown running out, or quitting: restores the previous mode. True when the previous mode is
    /// back (or nothing was pending); false when the display is gone (its return is then watched) or the restore failed.
    @discardableResult
    func revertPendingOnMain(_ id: DisplayID, timedOut: Bool) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let entry = pendingModes.entries[id] else { return true }
        endPendingChange(for: id)
        guard Self.isOnline(id) else {
            Log.warning(Self.category, "\(entry.label) is no longer connected; its previous resolution is restored if it comes back unconfirmed")
            if !isStopping { watchForReturn(entry) }
            return false
        }
        let restored = restorePreviousMode(of: id, key: entry.change.displayKey, previous: entry.previous,
                                           previousSpec: entry.change.previous, label: entry.label,
                                           previousIsSaved: entry.saved == .previous,
                                           reason: timedOut ? "not confirmed in time" : "reverted", notify: timedOut)
        if !restored, Self.isOnline(id), !isSoftDisconnected(id), !isStopping {
            scheduleUnconfirmedRevertRetry(for: entry.change.displayKey, displayID: id)
        }
        return restored
    }

    /// disconnect(): a display must not be disabled in its unconfirmed (session-only) mode, or it could come back in it
    /// long after the countdown. Restores the previous mode first; if that fails, the display's return is watched, so
    /// reconnecting it restores the previous mode then.
    func revertPendingBeforeDisconnect(_ id: DisplayID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let entry = pendingModes.entries[id] else { return }
        Log.info(Self.category, "\(entry.label): reverting the unconfirmed \(entry.applied.spec.label) before disconnecting it")
        if !revertPendingOnMain(id, timedOut: false) {
            cancelUnconfirmedRevertRetry(for: entry.change.displayKey)
            watchForReturn(entry)
        }
    }

    /// stop() (after reconnecting): no unconfirmed risky mode outlives the app. Watched displays that are online again
    /// in their unconfirmed mode get their previous mode, every pending change is reverted, and only then are the
    /// watches dropped. Synchronous.
    func revertAllPendingModes() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopPendingTimer()
        restoreReturnedDisplaysNow()
        for id in pendingModes.entries.keys.sorted() {
            revertPendingOnMain(id, timedOut: false)
        }
        pendingModes.returnWatches.removeAll()
        pendingModes.panels.closeAll()
    }

    /// After each refresh: drops changes of displays that disappeared (watching them for their return) or whose
    /// mode was changed elsewhere, and handles watched displays that came back.
    func reconcilePendingModes(with infos: [DisplayInfo]) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = Date()
        for (id, entry) in pendingModes.entries {
            guard let info = infos.first(where: { $0.id == id }) else {
                endPendingChange(for: id, reason: "\(entry.label) disappeared while \(entry.applied.spec.label) waited for confirmation")
                watchForReturn(entry)
                continue
            }
            if !info.isAsleep, now.timeIntervalSince(entry.appliedAt) > Self.pendingSettleTime {
                let set = modeSet(for: id)
                if !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(id) {
                    let current = set.mode(for: cgMode)
                    if !matchesAppliedMode(current, applied: entry.applied, on: id, checkModeID: true,
                                           appliedHasMonitorPanel: entry.appliedHasMonitorPanel,
                                           appliedListed: entry.appliedListed, in: set) {
                        endPendingChange(for: id, reason: "\(entry.label) switched to \(current.spec.label) outside the confirmation; "
                                             + "no longer waiting for it")
                        clearUnconfirmedMode(for: entry.change.displayKey)
                    }
                }
            }
        }

        for key in pendingModes.returnWatches.keys {
            guard let id = infos.first(where: { $0.key == key && !$0.isAsleep })?.id else { continue }
            // Not from inside the refresh that is running; from the run loop in the common modes, like the countdown.
            // The watch stays registered until then, so a quit in between still handles it (revertAllPendingModes).
            MainRunLoop.perform(inModes: [.common]) { [weak self] in
                guard let self, self.isRunning, !self.isStopping, Self.isOnline(id),
                      !self.isSoftDisconnected(id), CGDisplayIsAsleep(id) == 0,
                      CGDisplayCopyDisplayMode(id) != nil,
                      let watch = self.pendingModes.returnWatches.removeValue(forKey: key) else { return }
                self.restoreReturnedDisplay(id, key: key, watch: watch)
            }
        }
    }

    // MARK: - Helpers

    private func watchForReturn(_ entry: PendingModeRegistry.Entry) {
        pendingModes.returnWatches[entry.change.displayKey] = PendingModeRegistry.ReturnWatch(
            previous: entry.previous, previousSpec: entry.change.previous, previousListed: entry.previousListed,
            applied: entry.applied, appliedHasMonitorPanel: entry.appliedHasMonitorPanel,
            appliedListed: entry.appliedListed, label: entry.label, previousIsSaved: entry.saved == .previous,
            savedMode: entry.savedMode, savedModeHasMonitorPanel: entry.savedModeHasMonitorPanel,
            savedModeListed: entry.savedModeListed)
    }

    /// A watched display is online again: back in the unconfirmed mode (or a permanently-saved unconfirmed mode it
    /// chained off), its previous mode is restored. Back in the previous mode while the saved configuration may hold
    /// another one, the previous mode is saved again.
    private func restoreReturnedDisplay(_ id: DisplayID, key: DisplayKey, watch: PendingModeRegistry.ReturnWatch) {
        dispatchPrecondition(condition: .onQueue(.main))
        evictEmptyModeSet(for: id, retryMonitorPanel: true)
        let set = modeSet(for: id)
        guard !set.sortedPublic.isEmpty, let cgMode = CGDisplayCopyDisplayMode(id) else {
            // Mode list or current mode transiently unavailable: keep the record and run a bounded retry
            // (or keep the watch while stopping / offline).
            if isRunning, !isStopping, Self.isOnline(id), !isSoftDisconnected(id) {
                scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
            } else {
                pendingModes.returnWatches[key] = watch
            }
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
        if matchedApplied || matchedSaved {
            let unconfirmedLabel = matchedApplied ? watch.applied.spec.label : (watch.savedMode?.spec.label ?? watch.applied.spec.label)
            Log.warning(Self.category, "\(watch.label) came back with the unconfirmed \(unconfirmedLabel); restoring its previous mode")
            let restored = restorePreviousMode(of: id, key: key, previous: watch.previous, previousSpec: watch.previousSpec,
                                               label: watch.label, previousIsSaved: watch.previousIsSaved,
                                               reason: "it came back unconfirmed", notify: true)
            if !restored, isRunning, !isStopping, Self.isOnline(id), !isSoftDisconnected(id) {
                if watch.previousIsSaved {
                    scheduleUnconfirmedRevertRetry(for: key, displayID: id)
                } else {
                    scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
                }
            }
            return
        }
        let isPrevious = Self.isMatchingPrevious(current, watch: watch, in: set)
        if !watch.previousIsSaved, isPrevious {
            let saved = restorePreviousMode(of: id, key: key, previous: watch.previous, previousSpec: watch.previousSpec,
                                            label: watch.label, previousIsSaved: false, reason: "it came back", notify: false)
            if !saved, isRunning, !isStopping, Self.isOnline(id), !isSoftDisconnected(id) {
                scheduleReturnedDisplayRetry(for: key, displayID: id, watch: watch)
            }
        } else {
            clearUnconfirmedMode(for: key)
        }
    }

    /// stop(): the refresh is skipped while stopping, so the online list is read directly (a display reconnected a
    /// moment ago, or one that came back before the refresh ran).
    private func restoreReturnedDisplaysNow() {
        guard !pendingModes.returnWatches.isEmpty else { return }
        let disconnectedIDs = Set(disconnectedStore.read { $0.map(\.id) })
        for id in Self.onlineDisplayIDs() where !disconnectedIDs.contains(id) {
            let key = DisplayKey.make(for: id)
            guard !modeSet(for: id).sortedPublic.isEmpty, CGDisplayCopyDisplayMode(id) != nil,
                  let watch = pendingModes.returnWatches.removeValue(forKey: key) else { continue }
            restoreReturnedDisplay(id, key: key, watch: watch)
        }
    }

    /// Re-applies the mode from before an unconfirmed change, saved permanently. Uses the same mode when the display
    /// still offers it, else the best match of its description, else the display's default mode. When that mode is
    /// already current nothing changes, unless `previousIsSaved` is false (the saved configuration may hold another
    /// mode, see SavedMode): then the current mode is saved again. True when the previous mode is back.
    @discardableResult
    func restorePreviousMode(of id: DisplayID, key: DisplayKey, previous: DisplayMode?, previousSpec: DisplayModeSpec?,
                             label: String, previousIsSaved: Bool, reason: String, notify: Bool,
                             toastMessage: String? = nil) -> Bool {
        let set = modeSet(for: id)
        let target = previous.flatMap { resolve($0, in: set) }
            ?? previousSpec.flatMap { $0.bestMatch(in: set.sortedAll) }
            ?? set.safeFallbackMode
        guard let target else {
            AppState.shared.report(EkranError("\(label) offers no mode to return to."), context: "Restore the previous resolution")
            return false
        }
        do {
            if Self.currentModeNumber(id) == target.modeID {
                guard !previousIsSaved else {
                    pendingModes.returnWatches[key] = nil
                    clearUnconfirmedMode(for: key)
                    Log.info(Self.category, "\(label) already uses \(target.spec.label) again (\(reason))")
                    return true
                }
                try saveModePermanently(target, on: id, label: label)
                Log.info(Self.category, "\(label): saved \(target.spec.label) again (\(reason))")
            } else {
                try applyPermanently(target, on: id, label: label)
                Log.info(Self.category, "\(label): back to \(target.spec.label) (\(reason))")
                if notify {
                    AppState.shared.notify(toastMessage
                        ?? "\(label) is back at \(target.spec.label) because the new resolution was not confirmed.")
                }
            }
            pendingModes.returnWatches[key] = nil
            clearUnconfirmedMode(for: key)
            didChangeConfiguration(id, kind: .settleOnly)
            forgetKeptMode(of: id)
            refreshAfterChange("mode reverted")
            return true
        } catch {
            AppState.shared.report(error, context: "Could not restore the previous resolution of \(label)")
            return false
        }
    }

    /// The countdown is the safety net: a run-loop timer in the common modes keeps firing during menu tracking and
    /// every modal session (a DispatchSource on the main queue stalls while a main-queue block runs a modal).
    private func startPendingTimer() {
        guard pendingModes.timer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.pendingTimerFired() }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        pendingModes.timer = timer
    }

    private func stopPendingTimer() {
        pendingModes.timer?.invalidate()
        pendingModes.timer = nil
    }

    private func pendingTimerFired() {
        let now = Date()
        for (id, entry) in pendingModes.entries {
            let remaining = entry.change.deadline.timeIntervalSince(now)
            if remaining <= 0 {
                Log.info(Self.category, "\(entry.label): \(entry.applied.spec.label) was not confirmed within "
                             + "\(Int(ModeConfirmation.timeout)) s; reverting")
                revertPendingOnMain(id, timedOut: true)
            } else {
                pendingModes.panels.updateCountdown(for: id, remaining: remaining)
            }
        }
    }

    /// "2560 × 1440 HiDPI · 120 Hz".
    static func describe(_ mode: DisplayMode) -> String {
        var text = mode.resolutionLabel
        if mode.isHiDPI { text += " HiDPI" }
        if mode.refreshRate > 0 { text += " · \(mode.refreshLabel)" }
        return text
    }

    /// True when `current` is still the risky mode `applied`, rather than a safe public mode or another risky mode
    /// sharing its dimensions and refresh rate. Pass `checkModeID: true` while the display stays continuously online,
    /// and `false` after a reconnect where mode IDs can legitimately renumber. Compares `isHidden` and
    /// `isUsableForDesktopGUI` only when both modes were listed in a `ModeSet`, and `isVRR` only when both sides have
    /// MonitorPanel metadata.
    func matchesAppliedMode(_ current: DisplayMode, applied: DisplayMode, on id: DisplayID,
                            checkModeID: Bool, appliedHasMonitorPanel: Bool, appliedListed: Bool = true,
                            in modeSet: ModeSet? = nil) -> Bool {
        guard needsConfirmation(current, on: id) == needsConfirmation(applied, on: id) else { return false }
        guard Self.hasSameGeometryAndRefresh(current, applied) else { return false }

        let set = modeSet ?? self.modeSet(for: id)
        func sameAvailableAttributes(_ candidate: DisplayMode, _ target: DisplayMode) -> Bool {
            guard needsConfirmation(candidate, on: id) == needsConfirmation(target, on: id),
                  Self.hasSameGeometryAndRefresh(candidate, target) else { return false }
            if set.byID[candidate.modeID] != nil, appliedListed {
                guard candidate.isHidden == target.isHidden,
                      candidate.isUsableForDesktopGUI == target.isUsableForDesktopGUI else { return false }
            }
            if appliedHasMonitorPanel, set.monitorPanelModeIDs.contains(candidate.modeID) {
                guard candidate.isVRR == target.isVRR else { return false }
            }
            return true
        }

        if checkModeID, current.modeID == applied.modeID,
           !(appliedHasMonitorPanel && appliedListed && set.monitorPanelModeIDs.contains(current.modeID)) {
            return true
        }
        guard sameAvailableAttributes(current, applied) else { return false }
        if checkModeID, let listed = set.byID[applied.modeID], sameAvailableAttributes(listed, applied) {
            return current.modeID == applied.modeID
        }
        return true
    }

    /// True when `current` matches the pre-change mode recorded on `watch` (without trusting pre-disconnect mode IDs).
    /// When either mode is unlisted in its `ModeSet`, compares riskiness instead of strict `isHidden` and
    /// `isUsableForDesktopGUI`.
    static func isMatchingPrevious(_ current: DisplayMode, watch: PendingModeRegistry.ReturnWatch,
                                   in set: ModeSet) -> Bool {
        if let previous = watch.previous {
            guard hasSameGeometryAndRefresh(current, previous) else { return false }
            if set.byID[current.modeID] == nil || !watch.previousListed {
                return (current.isHidden || !current.isUsableForDesktopGUI)
                    == (previous.isHidden || !previous.isUsableForDesktopGUI)
            }
            return current.isHidden == previous.isHidden
                && current.isUsableForDesktopGUI == previous.isUsableForDesktopGUI
        }
        return watch.previousSpec?.matches(current) ?? false
    }

    private static func hasSameGeometryAndRefresh(_ a: DisplayMode, _ b: DisplayMode) -> Bool {
        a.width == b.width && a.height == b.height && a.pixelWidth == b.pixelWidth && a.pixelHeight == b.pixelHeight
            && (a.refreshRate <= 0 || b.refreshRate <= 0 || abs(a.refreshRate - b.refreshRate) < 0.6)
    }
}

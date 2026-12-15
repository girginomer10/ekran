import Foundation
import CoreGraphics
import EkranCore

/// Main-thread state of the next-session check of kept risky modes (DisplayService.checkKeptMode). `init` does no work.
final class KeptModeChecks {
    /// Every service has started and tentative changes are possible: displays are checked when they are first seen.
    var armed = false
    /// Displays looked at in this run (each one once).
    var checked: Set<DisplayKey> = []

    init() {}
}

/// Kept risky modes in the next login session. Keep commits the mode that is already current with "permanently"
/// (saveModePermanently), and macOS may not store a permanent configuration that changes nothing. A kept risky mode
/// is therefore recorded (DisplaySettings.keptMode) and checked once per display in a later login session, when the
/// display is first seen after start:
///  • still the kept mode → it was saved; the record is dropped;
///  • back at the mode from before → Ekran switches to the kept mode for real (a switch from another mode is saved)
///    and shows the confirmation panel again; its Revert or timeout switches back permanently, its Keep only ends the
///    countdown (PendingModeRegistry.SavedMode.applied);
///  • anything else (changed elsewhere, no longer offered, managed by HiDPI mirroring) → the record is dropped.
/// Any other mode change by Ekran drops the record (forgetKeptMode), and so does a change outside Ekran while the
/// display stays online in the session of the Keep (forgetKeptModesChangedElsewhere).
extension DisplayService {
    /// Ekran changed the mode of `id` some other way (a new tentative change, a permanent switch, a revert): a mode
    /// kept earlier is no longer the one to check in the next login session. Any thread; creates no settings entry.
    func forgetKeptMode(of id: DisplayID) {
        guard let key = key(for: id) else { return }
        MainThread.run {
            guard SettingsStore.shared.settings.displays[key]?.keptMode != nil else { return }
            SettingsStore.shared.updateDisplay(key) { $0.keptMode = nil }
            SettingsStore.shared.saveNow()
        }
    }

    /// End of every refresh: a mode kept in this login session that was changed outside Ekran while the display stayed
    /// online (System Settings, another app) is no longer the user's choice, so the next session must not switch back
    /// to it. A display that went away and came back in another mode keeps its record: macOS may have fallen back to
    /// the mode it had saved, which is what the next-session check is for.
    func forgetKeptModesChangedElsewhere(before: [DisplayInfo], after infos: [DisplayInfo]) {
        let displays = SettingsStore.shared.settings.displays
        guard displays.values.contains(where: { $0.keptMode != nil }) else { return }
        let session = LoginSession.current
        for info in infos {
            guard let record = displays[info.key]?.keptMode, record.session == session,
                  let current = info.currentMode, !record.applied.matches(current),
                  let earlier = before.first(where: { $0.key == info.key })?.currentMode, record.applied.matches(earlier),
                  pendingModes.entries[info.id] == nil else { continue }
            Log.info(Self.category, "\(displayLabel(info.id)) changed from the kept \(record.applied.label) to "
                         + "\(current.spec.label) outside Ekran; forgetting the kept resolution")
            SettingsStore.shared.updateDisplay(info.key) { $0.keptMode = nil }
        }
    }

    /// Scheduled by `scheduleStartupModeChecks` strictly after `checkUnconfirmedMode`.
    func checkKeptMode(_ key: DisplayKey) {
        guard isRunning, !isStopping else { return }
        let settings = SettingsStore.shared.displaySettings(for: key)
        guard let record = settings.keptMode else { return }
        guard record.session != LoginSession.current else {
            Log.debug(Self.category, "\(record.applied.label) was kept in this login session; it is checked in the next one")
            return
        }
        guard let info = display(key: key), Self.isOnline(info.id), !info.isAsleep, CGDisplayIsAsleep(info.id) == 0 else {
            // Gone or asleep before the check ran: check it when it is seen awake next.
            keptModeChecks.checked.remove(key)
            return
        }
        guard unconfirmedStore.read({ $0[key] == nil }) else {
            Log.debug(Self.category, "\(displayLabel(info.id)): skipping kept-mode check while an unconfirmed resolution record is active")
            return
        }
        let id = info.id
        let label = displayLabel(id)
        func forget(_ why: String) {
            Log.info(Self.category, "\(label): \(why); forgetting the kept \(record.applied.label)")
            SettingsStore.shared.updateDisplay(key) { $0.keptMode = nil }
        }

        if settings.hiDPIMirror?.enabled == true || AppState.shared.hiDPIMirrors[id] != nil {
            forget("HiDPI mirroring manages its resolution")
            return
        }
        if pendingModes.entries[id] != nil {
            forget("its resolution is being changed")
            return
        }
        let set = modeSet(for: id)
        guard !set.sortedPublic.isEmpty, !set.sortedAll.isEmpty,
              let cgMode = CGDisplayCopyDisplayMode(id) else {
            keptModeChecks.checked.remove(key)
            return
        }
        let current = set.mode(for: cgMode)
        if record.applied.matches(current) {
            forget("it still uses the kept resolution, so it was saved")
            return
        }
        guard let previous = record.previous, previous.matches(current) else {
            forget("it uses \(current.spec.label), which is neither the kept resolution nor the one before it")
            return
        }
        let matches = set.sortedAll.filter(record.applied.matches)
        guard let target = matches.first(where: { $0.isVRR == current.isVRR }) ?? matches.first else {
            forget("it no longer offers that resolution")
            return
        }

        // Back at the mode from before the Keep: the commit of the (already current) kept mode was not saved. A switch
        // from another mode is saved (MonitorPanel for a hidden mode, CoreGraphics for a public one). Persist an
        // unconfirmed record synchronously first so a crash before Keep restores `current` on the next launch.
        let unconfirmed = UnconfirmedModeRecord(
            applied: target.spec,
            appliedModeID: target.modeID,
            appliedPixelWidth: target.pixelWidth,
            appliedPixelHeight: target.pixelHeight,
            previous: current.spec,
            previousModeID: current.modeID,
            displayName: label,
            appliedAt: Date(),
            session: LoginSession.current,
            appliedWasPermanent: true
        )
        do {
            try saveUnconfirmedMode(unconfirmed, for: key)
        } catch {
            AppState.shared.report(
                EkranError("Did not switch \(label) to \(target.spec.label) because Ekran could not save its safety record (\(error.localizedDescription))."),
                context: "Restore the resolution you kept for \(label)"
            )
            return
        }
        do {
            try applyPermanently(target, on: id, label: label)
        } catch {
            clearUnconfirmedMode(for: key)
            AppState.shared.report(error, context: "Could not switch \(label) to the resolution you kept")
            forget("switching to it failed")
            SettingsStore.shared.saveNow()
            return
        }
        Log.info(Self.category, "\(label) came up at \(current.spec.label) in this login session although \(record.applied.label) "
                     + "was kept (macOS had not saved it); switched to it again [mode \(target.modeID)], saved, and waiting "
                     + "\(Int(ModeConfirmation.timeout)) s for confirmation")
        SettingsStore.shared.updateDisplay(key) { settings in
            settings.keptMode = nil
            // Until it is kept again, the mode it came up in is the protected one, as during any tentative change
            // (configuration protection must not re-apply the kept mode after a Revert; Keep protects it again).
            if settings.protectedMode == record.applied { settings.protectedMode = current.spec }
        }
        SettingsStore.shared.saveNow()
        beginPendingChange(for: id, key: key, label: label, previous: current,
                           previousListed: set.byID[current.modeID] != nil,
                           applied: target, appliedHasMonitorPanel: set.monitorPanelModeIDs.contains(target.modeID),
                           appliedListed: set.byID[target.modeID] != nil, appliedIsSaved: true)
        // Lets configuration protection treat the switch as the user's.
        didChangeConfiguration(id, kind: .settleOnly)
        refreshAfterChange("kept mode switched to again")
    }
}

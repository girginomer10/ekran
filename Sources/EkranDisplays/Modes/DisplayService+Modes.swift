import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

extension DisplayService {
    // MARK: - Listing

    public func modes(for id: DisplayID, includeHidden: Bool) -> [DisplayMode] {
        let hideUnsafe = hideUnsafeModesSetting.snapshot
        return modeSet(for: id).list(includeHidden: includeHidden, hideUnsafe: hideUnsafe)
    }

    public func currentMode(for id: DisplayID) -> DisplayMode? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return modeSet(for: id).mode(for: mode)
    }

    /// The mode set of any online display, including one created a moment ago (not yet enumerated).
    /// Cached per display ID and validated against the public mode list, so a reused display ID or a changed
    /// mode list never returns stale modes.
    func modeSet(for id: DisplayID) -> ModeSet {
        let publicModes = ModeSet.publicModes(id)
        let fingerprint = ModeSet.fingerprint(publicModes)
        let cached = modeStore.read { store in (store.sets[id], store.monitorPanelModes[id], store.unknownToMonitorPanel.contains(id)) }
        if let set = cached.0, set.fingerprint == fingerprint { return set }

        let monitorPanelAvailable = EKMonitorPanelAvailable()
        var records: [MPModeRecord]?
        var isFinal = !monitorPanelAvailable
        var markUnknown = false
        if let captured = cached.1, captured.fingerprint == fingerprint {
            records = captured.records
            isFinal = true
        } else if monitorPanelAvailable, Thread.isMainThread {
            if !cached.2 {
                records = MPModeRecord.parse(EKMPCopyAllModes(id))
                markUnknown = records == nil
            }
            isFinal = true
        }

        let set = ModeSet.build(displayID: id, publicModes: publicModes, fingerprint: fingerprint, monitorPanel: records, isFinal: isFinal)
        if set.isFinal {
            modeStore.write { store in
                store.sets[id] = set
                if let records { store.monitorPanelModes[id] = MonitorPanelModes(fingerprint: fingerprint, records: records) }
                if markUnknown { store.unknownToMonitorPanel.insert(id) }
            }
        } else {
            // Built off the main thread without MonitorPanel data: warm the cache on the main thread so later
            // calls get VRR flags and MonitorPanel's hidden modes.
            DispatchQueue.main.async { [weak self] in _ = self?.modeSet(for: id) }
        }
        return set
    }

    // MARK: - Switching

    public func setMode(_ mode: DisplayMode, for id: DisplayID, confirmation: ModeConfirmation) throws {
        let label = displayLabel(id)
        guard Self.isOnline(id) else { throw EkranError("\(label) is not connected.") }
        let set = modeSet(for: id)
        guard let target = resolve(mode, in: set) else {
            throw EkranError("\(mode.spec.label) is not available on \(label).")
        }
        let risky = needsConfirmation(target, on: id)
        let tentative = confirmation == .automatic && risky
        let pending = MainThread.sync { pendingModes.entries[id] }

        if let current = CGDisplayCopyDisplayMode(id), current.ioDisplayModeID == target.modeID {
            if let pending, pending.applied.modeID == target.modeID {
                // The mode waiting for confirmation: an explicit confirmation keeps it, otherwise the countdown goes on.
                if tentative {
                    Log.debug(Self.category, "\(label) already uses \(target.spec.label) (waiting for confirmation)")
                } else {
                    confirmPendingMode(for: id)
                }
                return
            }
            if !tentative, risky {
                try saveModePermanently(target, on: id, label: label)
            }
            let key = key(for: id)
            if pending != nil {
                MainThread.sync {
                    endPendingChange(for: id, reason: "\(label) no longer uses its unconfirmed mode")
                    if let key {
                        pendingModes.returnWatches[key] = nil
                        clearUnconfirmedMode(for: key)
                    }
                }
            } else if !tentative, let key {
                MainThread.sync {
                    pendingModes.returnWatches[key] = nil
                    clearUnconfirmedMode(for: key)
                }
            }
            Log.debug(Self.category, "\(label) already uses \(target.spec.label)")
            // A risky mode is only protected once the user keeps it in the confirmation; clear any earlier safe
            // protectedMode when a risky mode is chosen permanently (preserving prior protectedMode if unconfirmed).
            if tentative, let key, unconfirmedStore.read({ $0[key] != nil }) {
                didChangeConfiguration(id, kind: .settleOnly)
            } else {
                persistModeChoice(target, risky: risky, for: id, key: key)
            }
            if !tentative {
                let preserveKept = risky && MainThread.sync {
                    key.flatMap { SettingsStore.shared.settings.displays[$0]?.keptMode?.applied.matches(target) } == true
                }
                if !preserveKept { forgetKeptMode(of: id) }
            }
            return
        }

        if tentative {
            if let pending, pending.previous?.modeID == target.modeID {
                // Going back to the mode from before the unconfirmed change is a revert: the display showed that mode
                // before, and the saved configuration still holds it.
                MainThread.sync { _ = revertPendingOnMain(id, timedOut: false) }
                return
            }
            guard isRunning, !isStopping else {
                throw EkranError("\(target.spec.label) has to be confirmed, which is not possible while Ekran is starting or quitting.")
            }
            guard let key = key(for: id) else { throw EkranError("\(label) is not connected.") }
            // Revert returns to the mode from before the FIRST unconfirmed change (a confirmed or system-chosen mode).
            let prior = unconfirmedStore.read { $0[key] }
            let current = CGDisplayCopyDisplayMode(id).map { set.mode(for: $0) }
            let previous: DisplayMode?
            let previousListed: Bool
            var priorMatchedUnconfirmed = false
            if let pending {
                previous = pending.previous
                previousListed = pending.previousListed
            } else if let current {
                if let prior, matchesUnconfirmed(current, record: prior, on: id, in: set) {
                    priorMatchedUnconfirmed = true
                    let recovery = resolveRecoveryTarget(for: prior, current: current, on: id, in: set)
                    if recovery?.modeID == target.modeID {
                        // Returning to the confirmed mode from before the unconfirmed switch after pending ended
                        // (e.g. a failed Keep or Revert): restore permanently instead of starting a self-referential
                        // tentative switch.
                        try applyPermanently(target, on: id, label: label)
                        Log.info(Self.category, "\(label): back to \(target.spec.label) (reverted unconfirmed \(prior.applied.label))")
                        MainThread.sync {
                            pendingModes.returnWatches[key] = nil
                            clearUnconfirmedMode(for: key)
                        }
                        didChangeConfiguration(id, kind: .settleOnly)
                        forgetKeptMode(of: id)
                        refreshAfterChange("mode reverted")
                        return
                    }
                    previous = recovery
                    previousListed = recovery != nil
                } else {
                    previous = current
                    previousListed = set.byID[current.modeID] != nil
                }
            } else {
                previous = nil
                previousListed = false
            }
            let carryPriorSaved = pending != nil || priorMatchedUnconfirmed || current == nil
            let savedApplied: DisplayModeSpec? = pending?.saved == .applied
                ? pending?.applied.spec
                : (pending?.savedMode?.spec ?? (carryPriorSaved ? (prior?.appliedWasPermanent == true ? prior?.applied : prior?.savedApplied) : nil))
            let priorSavedMode: DisplayMode?
            let priorSavedModeHasMonitorPanel: Bool
            let priorSavedModeListed: Bool
            if let pending {
                if pending.saved == .applied {
                    priorSavedMode = pending.applied
                    priorSavedModeHasMonitorPanel = pending.appliedHasMonitorPanel
                    priorSavedModeListed = pending.appliedListed
                } else {
                    priorSavedMode = pending.savedMode
                    priorSavedModeHasMonitorPanel = pending.savedModeHasMonitorPanel
                    priorSavedModeListed = pending.savedModeListed
                }
            } else if carryPriorSaved, let prior {
                if prior.appliedWasPermanent {
                    if let current, prior.applied.matches(current) {
                        priorSavedMode = current
                        priorSavedModeHasMonitorPanel = set.monitorPanelModeIDs.contains(current.modeID)
                        priorSavedModeListed = set.byID[current.modeID] != nil
                    } else {
                        let resolved = resolveSavedRiskyMode(prior.applied,
                                                             modeID: prior.session == LoginSession.current ? prior.appliedModeID : nil,
                                                             pixelWidth: prior.appliedPixelWidth,
                                                             pixelHeight: prior.appliedPixelHeight,
                                                             on: id, in: set)
                        priorSavedMode = resolved
                        priorSavedModeHasMonitorPanel = resolved.map { set.monitorPanelModeIDs.contains($0.modeID) } ?? false
                        priorSavedModeListed = resolved.map { set.byID[$0.modeID] != nil } ?? false
                    }
                } else if let savedSpec = prior.savedApplied {
                    let resolved = resolveSavedRiskyMode(savedSpec, modeID: nil, pixelWidth: nil, pixelHeight: nil,
                                                         on: id, in: set)
                    priorSavedMode = resolved
                    priorSavedModeHasMonitorPanel = resolved.map { set.monitorPanelModeIDs.contains($0.modeID) } ?? false
                    priorSavedModeListed = resolved.map { set.byID[$0.modeID] != nil } ?? false
                } else {
                    priorSavedMode = nil
                    priorSavedModeHasMonitorPanel = false
                    priorSavedModeListed = false
                }
            } else {
                priorSavedMode = nil
                priorSavedModeHasMonitorPanel = false
                priorSavedModeListed = false
            }
            let record = UnconfirmedModeRecord(
                applied: target.spec,
                appliedModeID: target.modeID,
                appliedPixelWidth: target.pixelWidth,
                appliedPixelHeight: target.pixelHeight,
                previous: previous?.spec,
                previousModeID: previous?.modeID,
                displayName: label,
                appliedAt: Date(),
                session: LoginSession.current,
                appliedWasPermanent: false,
                savedApplied: savedApplied
            )
            let priorCheckState: (checked: Bool, failedResaveWatch: PendingModeRegistry.ReturnWatch?)
            do {
                priorCheckState = try MainThread.sync {
                    Result {
                        let state = (unconfirmedChecks.checked.contains(key), unconfirmedChecks.failedResaveWatches[key])
                        try saveUnconfirmedMode(record, for: key)
                        return state
                    }
                }.get()
            } catch {
                throw EkranError("Did not switch \(label) to \(target.spec.label) because Ekran could not save its safety record (\(error.localizedDescription)).")
            }
            do {
                try applyForSession(target, on: id, label: label)
            } catch {
                MainThread.sync {
                    if let prior {
                        do {
                            try saveUnconfirmedMode(prior, for: key)
                            if priorCheckState.checked { unconfirmedChecks.checked.insert(key) }
                            if let watch = priorCheckState.failedResaveWatch {
                                unconfirmedChecks.failedResaveWatches[key] = watch
                            }
                        } catch {
                            Log.error(Self.category, "Could not restore the earlier unconfirmed resolution record for \(label): \(error)")
                        }
                    } else {
                        clearUnconfirmedMode(for: key)
                    }
                }
                throw error
            }
            Log.info(Self.category, "\(label): switched to \(target.spec.label)\(target.isHidden ? " (hidden mode)" : "") "
                         + "[mode \(target.modeID)] for this session; waiting \(Int(ModeConfirmation.timeout)) s for confirmation")
            MainThread.sync {
                beginPendingChange(for: id, key: key, label: label, previous: previous, previousListed: previousListed,
                                   applied: target, appliedHasMonitorPanel: set.monitorPanelModeIDs.contains(target.modeID),
                                   appliedListed: set.byID[target.modeID] != nil,
                                   savedMode: priorSavedMode, savedModeHasMonitorPanel: priorSavedModeHasMonitorPanel,
                                   savedModeListed: priorSavedModeListed, hasPermanentSaved: savedApplied != nil)
            }
            // Lets configuration protection treat the switch as the user's (without making it the protected mode).
            didChangeConfiguration(id, kind: .settleOnly)
            forgetKeptMode(of: id)
        } else {
            try applyPermanently(target, on: id, label: label)
            Log.info(Self.category, "\(label): switched to \(target.spec.label)\(target.isHidden ? " (hidden mode)" : "") [mode \(target.modeID)]")
            let key = key(for: id)
            MainThread.sync {
                if pending != nil {
                    endPendingChange(for: id, reason: "\(label): the unconfirmed mode was replaced by \(target.spec.label)")
                }
                // A new change for the display: it no longer matters in which mode it would come back.
                if let key {
                    pendingModes.returnWatches[key] = nil
                    clearUnconfirmedMode(for: key)
                }
            }
            // Only a safe mode becomes the protected mode here. A risky one is protected once the user keeps it in the
            // confirmation panel, never because a caller skipped the confirmation (`--keep`, links); clear any earlier
            // safe protectedMode so configuration protection does not later undo an explicit `--keep` switch.
            persistModeChoice(target, risky: risky, for: id, key: key)
            forgetKeptMode(of: id)
        }
        refreshAfterChange("mode change")
    }

    public func setMode(matching spec: DisplayModeSpec, for id: DisplayID, confirmation: ModeConfirmation) throws {
        let label = displayLabel(id)
        guard Self.isOnline(id) else { throw EkranError("\(label) is not connected.") }
        let set = modeSet(for: id)
        let current = currentMode(for: id)
        // Prefer modes allowed by the "hide unsafe modes" setting, then any mode; keep the current VRR state.
        func pick(_ list: [DisplayMode]) -> DisplayMode? {
            if let current, let match = spec.bestMatch(in: list.filter { $0.isVRR == current.isVRR }) { return match }
            return spec.bestMatch(in: list)
        }
        let allowed = set.list(includeHidden: true, hideUnsafe: hideUnsafeModesSetting.snapshot)
        guard let mode = pick(allowed) ?? pick(set.sortedAll) else {
            throw EkranError("\(label) has no \(spec.label) mode.")
        }
        try setMode(mode, for: id, confirmation: confirmation)
    }

    /// Fires `userChangedConfiguration` and updates `protectedMode`: records safe modes, and clears any earlier
    /// protected mode when a risky mode is applied permanently (without creating an empty DisplaySettings entry).
    private func persistModeChoice(_ target: DisplayMode, risky: Bool, for id: DisplayID, key: DisplayKey?) {
        if !risky {
            didChangeConfiguration(id, kind: .property) { $0.protectedMode = target.spec }
            return
        }
        let hasProtected = MainThread.sync {
            key.flatMap { SettingsStore.shared.settings.displays[$0]?.protectedMode } != nil
        }
        didChangeConfiguration(id, kind: .property, persist: hasProtected ? { $0.protectedMode = nil } : nil)
    }

    /// Resolves a previously permanently-saved risky mode from a prior unconfirmed record in `set`.
    private func resolveSavedRiskyMode(_ spec: DisplayModeSpec, modeID: Int32?, pixelWidth: Int?, pixelHeight: Int?,
                                       on id: DisplayID, in set: ModeSet) -> DisplayMode? {
        if let modeID, let listed = set.byID[modeID],
           needsConfirmation(listed, on: id), spec.matches(listed),
           pixelWidth.map({ listed.pixelWidth == $0 }) ?? true,
           pixelHeight.map({ listed.pixelHeight == $0 }) ?? true {
            return listed
        }
        let riskyModes = set.sortedAll.filter { needsConfirmation($0, on: id) }
        return spec.bestMatch(in: riskyModes) ?? spec.bestMatch(in: set.sortedAll)
    }

    /// A risky mode (hidden, or not meant for the desktop) can leave a display without a picture, so with
    /// `.automatic` it is applied tentatively. Ekran's own virtual screens and HiDPI helpers are exempt: they have no
    /// signal to lose (a HiDPI panel keeps its own mode while it mirrors its helper), and the virtual screen service
    /// switches their modes itself.
    func needsConfirmation(_ mode: DisplayMode, on id: DisplayID) -> Bool {
        (mode.isHidden || !mode.isUsableForDesktopGUI) && !isOwnVirtual(id)
    }

    /// Finds the caller's mode on this display. Mode IDs can change across reconnects, so fall back to the
    /// same pixel geometry/refresh when the ID no longer describes the same mode.
    func resolve(_ mode: DisplayMode, in set: ModeSet) -> DisplayMode? {
        if let known = set.byID[mode.modeID], known.width == mode.width, known.height == mode.height,
           known.pixelWidth == mode.pixelWidth, known.pixelHeight == mode.pixelHeight,
           mode.refreshRate <= 0 || known.refreshRate <= 0 || abs(known.refreshRate - mode.refreshRate) < 0.6 {
            return known
        }
        let candidates = set.sortedAll.filter {
            $0.width == mode.width && $0.height == mode.height && $0.pixelWidth == mode.pixelWidth
                && $0.pixelHeight == mode.pixelHeight && $0.isVRR == mode.isVRR
        }
        return mode.spec.bestMatch(in: candidates) ?? mode.spec.bestMatch(in: set.sortedAll)
    }

    /// Switches for the login session only (tentative modes): the saved display configuration keeps the previous
    /// mode. Hidden modes go through CGS here, never through MonitorPanel, whose setModeNumber saves the mode.
    private func applyForSession(_ target: DisplayMode, on id: DisplayID, label: String) throws {
        let publicMode = ModeSet.publicModes(id).first { $0.ioDisplayModeID == target.modeID }
        do {
            try performConfiguration(.forSession) { config in
                if let publicMode {
                    try check(CGConfigureDisplayWithDisplayMode(config, id, publicMode, nil), "configure the mode")
                } else {
                    try check(EKCGSConfigureDisplayMode(config, id, target.modeID), "configure the hidden mode")
                }
            }
        } catch {
            throw describeFailure(error, "Could not switch \(label) to \(target.spec.label)")
        }
    }

    /// Switches and saves the mode in the display configuration (public API for public modes, MonitorPanel/CGS for
    /// hidden ones).
    func applyPermanently(_ target: DisplayMode, on id: DisplayID, label: String) throws {
        if let publicMode = ModeSet.publicModes(id).first(where: { $0.ioDisplayModeID == target.modeID }) {
            try applyPublicMode(publicMode, target: target, on: id, label: label)
        } else {
            try applyHiddenMode(target, on: id, label: label)
        }
    }

    /// Keep: saves `target`, normally the current (session-only) mode, in the display configuration. The current mode
    /// is committed "permanently" in a transaction of its own: CGSConfigureDisplayMode for a hidden mode, the CG
    /// transaction with the same mode for a public one. Never MonitorPanel's setModeNumber, which does nothing (and
    /// reports success) for the mode that is already current. A target that is no longer current is switched to for
    /// real, which saves it as well. (macOS may still skip saving a permanent transaction that changes nothing; the
    /// caller records kept risky modes for the next login session, see DisplaySettings.keptMode.)
    func saveModePermanently(_ target: DisplayMode, on id: DisplayID, label: String) throws {
        guard Self.currentModeNumber(id) == target.modeID else {
            Log.info(Self.category, "\(label) no longer uses \(target.spec.label); switching to it")
            try applyPermanently(target, on: id, label: label)
            return
        }
        if let publicMode = ModeSet.publicModes(id).first(where: { $0.ioDisplayModeID == target.modeID }) {
            try applyPublicMode(publicMode, target: target, on: id, label: label)
        } else {
            try commitHiddenMode(target, on: id, failure: "Could not save \(target.spec.label) for \(label)")
        }
        Log.debug(Self.category, "\(label): committed the current mode \(target.modeID) permanently")
    }

    /// The current mode number (CGS, else CoreGraphics), nil if unknown. Same numbering as DisplayMode.modeID.
    static func currentModeNumber(_ id: DisplayID) -> Int32? {
        let number = EKCGSGetCurrentDisplayModeNumber(id)
        if number >= 0 { return number }
        return CGDisplayCopyDisplayMode(id)?.ioDisplayModeID
    }

    private func applyPublicMode(_ mode: CGDisplayMode, target: DisplayMode, on id: DisplayID, label: String) throws {
        do {
            try performConfiguration(.permanently) { config in
                try check(CGConfigureDisplayWithDisplayMode(config, id, mode, nil), "configure the mode")
            }
        } catch {
            throw describeFailure(error, "Could not switch \(label) to \(target.spec.label)")
        }
    }

    /// Hidden modes: MonitorPanel's setModeNumber (main thread), falling back to CGSConfigureDisplayMode.
    /// setModeNumber compares the requested mode with the current one before it opens a configuration and returns 0
    /// without writing anything when they are equal, so its 0 means nothing for the current mode: that mode is
    /// committed through CGS directly.
    private func applyHiddenMode(_ target: DisplayMode, on id: DisplayID, label: String) throws {
        if Self.currentModeNumber(id) == target.modeID {
            try commitHiddenMode(target, on: id, failure: "Could not switch \(label) to \(target.spec.label)")
            return
        }
        let panelResult: Int32 = isKnownToMonitorPanel(id) ? MainThread.sync { EKMPSetModeNumber(id, target.modeID) } : -1
        if panelResult == 0 { return }
        Log.warning(Self.category, "MonitorPanel could not select mode \(target.modeID) on \(label) (result \(panelResult)); trying CGS")
        try commitHiddenMode(target, on: id,
                             failure: "Could not switch \(label) to \(target.spec.label) (MonitorPanel result \(panelResult))")
    }

    /// CGSConfigureDisplayMode completed "permanently": switches to the mode when needed and saves it.
    private func commitHiddenMode(_ target: DisplayMode, on id: DisplayID, failure: String) throws {
        do {
            try performConfiguration(.permanently) { config in
                try check(EKCGSConfigureDisplayMode(config, id, target.modeID), "configure the hidden mode")
            }
        } catch {
            throw describeFailure(error, failure)
        }
    }
}

import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

/// Backend detection, reading current values, restoring saved values and tracking displays.
extension BrightnessService {
    /// Displays seen before DDC's first channel scan wait for it at most this long after start (safety net for a
    /// scan that never finishes).
    static let initialDDCScanTimeout: TimeInterval = 10
    /// A display connected later waits at most this long for the DDC rescan its connection triggers (less as soon as
    /// that rescan has finished, with or without a channel).
    static let ddcDiscoveryGrace: TimeInterval = 4
    /// Minimum spacing of the two probes without any DDC answer after which automatic mode gives up on DDC, so a
    /// monitor that was briefly asleep or busy is not misjudged.
    static let ddcConfirmDelay: TimeInterval = 6
    /// After wake, a channel judged silent is probed once more this late (monitors may take a while to answer).
    static let ddcWakeRecheckDelay: TimeInterval = 10

    // MARK: - Display enumeration

    func displayInfo(_ id: DisplayID) -> DisplayInfo? {
        AppState.shared.display(id) ?? Services.display?.display(id: id)
    }

    func currentDisplayIDs() -> [DisplayID] {
        let fromState = AppState.shared.displays.map(\.id)
        if !fromState.isEmpty { return fromState }
        if let fromService = Services.display?.displays.map(\.id), !fromService.isEmpty { return fromService }
        return Self.onlineDisplayIDs()
    }

    func isOnline(_ id: DisplayID) -> Bool {
        if displayInfo(id) != nil { return true }
        // The display service has not published anything yet (early launch): ask CoreGraphics.
        if AppState.shared.displays.isEmpty, Services.display?.displays.isEmpty ?? true {
            return Self.onlineDisplayIDs().contains(id)
        }
        return false
    }

    static func onlineDisplayIDs() -> [DisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func fallbackKind(_ id: DisplayID) -> DisplayKind {
        if CGDisplayIsBuiltin(id) != 0 { return .builtIn }
        if CGDisplayVendorNumber(id) == EkranApp.virtualVendorID { return .virtual }
        return .external
    }

    func makeEntry(_ id: DisplayID) -> DisplayEntry {
        let info = displayInfo(id)
        let entry = DisplayEntry(id: id, key: info?.key ?? DisplayKey.make(for: id), kind: info?.kind ?? Self.fallbackKind(id))
        entry.lastSoftwareSent = (Services.color?.softwareBrightness(for: id) ?? 1).clamped(to: 0...1)
        return entry
    }

    func builtInEntry() -> DisplayEntry? {
        entries.values.first { $0.isBuiltIn }
    }

    /// Returns the entry for `id`, creating it on first contact (e.g. a command for a display that connected a
    /// moment ago). The backend is detected synchronously so the request can be honoured right away (while DDC
    /// discovery still has to decide it, the request is kept and applied afterwards); real values are read in the
    /// background afterwards. The same applies to an entry whose first refresh has not decided anything yet (it is
    /// still waiting for DisplayServices): without that, its backend would read `.none` and the request would be
    /// dropped as if brightness control were off.
    func ensureEntry(_ id: DisplayID) -> DisplayEntry? {
        if let entry = entries[id] {
            if started, !entry.hasModel, !entry.awaitingDDC { detectBackendNow(entry) }
            return entry
        }
        guard started, isOnline(id) else { return nil }
        let entry = makeEntry(id)
        entries[id] = entry
        Log.debug(Self.category, "Tracking \(displayName(entry)) (\(entry.kind.label), id \(id))")
        // First contact with a display that just connected: it is restored like any other connection (a value
        // the caller sets right away supersedes that).
        entry.pendingRestore = SettingsStore.shared.settings.brightness.restoreOnLaunch
        detectBackendNow(entry)
        DispatchQueue.main.async { [weak self] in self?.refreshDisplay(id, reason: .manual) }
        return entry
    }

    /// Synchronous backend detection for ensureEntry: the model shows the last known level (software: what is on
    /// screen) until the refresh that follows reads the real values, or the display waits for DDC discovery.
    private func detectBackendNow(_ entry: DisplayEntry) {
        let id = entry.id
        let settings = displaySettings(entry)
        entry.canNative = entry.isPhysical && EKDisplayServicesCanChangeBrightness(id)
        entry.ddcAvailable = entry.isPhysical && settings.ddcEnabled && (Services.ddc?.isAvailable(for: id) ?? false)
        refreshXDR(entry)
        if awaitingDDCDiscovery(entry, settings: settings) {
            holdForDDCDiscovery(entry)
        } else {
            switchBackend(entry, to: resolveBackend(entry, preference: settings.brightnessBackend), from: .none)
            if entry.backend == .software {
                setModelTarget(entry, curve.combinedValue(software: currentSoftware(entry)))
            } else {
                setModelTarget(entry, savedBrightness(entry) ?? 1)
            }
            entry.hasModel = true
            publish(entry)
        }
    }

    // MARK: - Refresh

    func scheduleRefreshAll() {
        refreshAllDebouncer.call { [weak self] in self?.refreshAllNow(reason: .manual) }
    }

    func refreshAllNow(reason: RefreshReason) {
        guard started else { return }
        let ids = currentDisplayIDs()
        let online = Set(ids)
        for id in Array(entries.keys) where !online.contains(id) { removeEntry(id) }
        for id in ids { refreshDisplay(id, reason: reason) }
        configureTimers()
    }

    func refreshDisplay(_ id: DisplayID, reason requestedReason: RefreshReason) {
        guard started else { return }
        guard isOnline(id) else {
            removeEntry(id)
            return
        }
        var reason = requestedReason
        let entry: DisplayEntry
        if let existing = entries[id] {
            entry = existing
            if let info = displayInfo(id) { entry.update(from: info) }
        } else {
            entry = makeEntry(id)
            entries[id] = entry
            // A display we have not seen before is a (re)connection as far as restoring goes.
            if reason != .launch { reason = .connected }
            Log.debug(Self.category, "Tracking \(displayName(entry)) (\(entry.kind.label), id \(id))")
        }
        if reason.restoresSavedValues, SettingsStore.shared.settings.brightness.restoreOnLaunch {
            entry.pendingRestore = true
        }
        entry.refreshToken &+= 1
        let token = entry.refreshToken
        guard entry.isPhysical else {
            continueRefresh(id, token: token, canNative: false, nativeValue: nil)
            return
        }
        // DisplayServices capability and level are read off the main thread.
        nativeIO.query(id) { [weak self] canChange, value in
            self?.continueRefresh(id, token: token, canNative: canChange, nativeValue: value)
        }
    }

    private func continueRefresh(_ id: DisplayID, token: Int, canNative: Bool, nativeValue: Double?) {
        guard started, let entry = entries[id], entry.refreshToken == token else { return }
        let settings = displaySettings(entry)
        entry.canNative = canNative
        let ddcAvailable = entry.isPhysical && settings.ddcEnabled && (Services.ddc?.isAvailable(for: id) ?? false)
        if ddcAvailable != entry.ddcAvailable {
            entry.ddcAvailable = ddcAvailable
            if !ddcAvailable { entry.resetDDCState() }
        }
        refreshXDR(entry)

        if awaitingDDCDiscovery(entry, settings: settings) {
            holdForDDCDiscovery(entry)
            return
        }
        if entry.awaitingDDC {
            entry.awaitingDDC = false
            cancelDiscoveryCheck(entry)
            Log.debug(Self.category, "\(displayName(entry)): DDC discovery \(ddcAvailable ? "found a channel" : "found no channel")")
        }

        let hadModel = entry.hasModel
        let previous = entry.backend
        let previousHardwareKnown = entry.hardwareKnown
        let previousUserChange = entry.lastUserChange
        let backend = resolveBackend(entry, preference: settings.brightnessBackend)
        if backend != previous || !hadModel {
            switchBackend(entry, to: backend, from: previous)
        }
        if previous == .software, backend == .ddc, let deferred = entry.deferredSoftwareLevel {
            if entry.pendingUserLevel == nil {
                entry.pendingUserLevel = deferred
                entry.pendingUserLevelAt = entry.deferredSoftwareLevelAt
                entry.pendingUserOrigin = .user
            }
            clearDeferredSoftwareLevel(entry)
        } else if backend != .software || (!entry.ddcAvailable && ddcScanCovered(entry)) {
            clearDeferredSoftwareLevel(entry)
        }

        if let pending = entry.pendingUserLevel, backend != .none, isPendingSupersededBySync(entry) {
            Log.debug(Self.category, "\(displayName(entry)): discarding pending brightness \(pending.percentString) superseded by brightness sync")
            clearPendingUserLevel(entry)
        }

        var appliedRequest = false
        var keptUserChange = false
        if entry.pendingUserLevel != nil, backend != .none {
            // A request made while DDC discovery ran wins over the saved level and the monitor's own reading.
            appliedRequest = applyPendingUserLevel(entry, probed: false)
        } else {
            switch backend {
            case .native:
                if adoptNative(entry, value: nativeValue),
                   !isChangeSupersededBySync(entry, at: entry.lastUserChange) {
                    keptUserChange = true
                }
            case .software:
                let keepTarget = keepsTarget(entry, hadModel: hadModel, previous: previous,
                                             previousHardwareKnown: previousHardwareKnown)
                adoptSoftware(entry, keepTarget: keepTarget)
                let changedAt = backend == previous ? entry.lastUserChange : previousUserChange
                if keepTarget, changedAt > .distantPast,
                   !isChangeSupersededBySync(entry, at: changedAt) {
                    keptUserChange = true
                }
            case .ddc:
                // Real values arrive with the probe. Until then show the last known / saved value and write nothing.
                if !hadModel { setModelTarget(entry, savedBrightness(entry) ?? 1) }
            case .none:
                adoptDisabled(entry)
            }
        }
        entry.hasModel = true
        publish(entry)
        if entry.ddcAvailable { startProbe(entry, token: token) }
        configureTimers()
        updateSyncReadiness(entry, keepingUserLevel: appliedRequest || keptUserChange)
    }

    /// Software backend: keep the current target when we own it (already software), or when the user set a value
    /// the hardware never confirmed (DDC writes failed, or a silent DDC channel swallowed them). Otherwise derive it
    /// from what is on screen, so a backend switch does not suddenly change the picture.
    private func keepsTarget(_ entry: DisplayEntry, hadModel: Bool, previous: BrightnessBackend, previousHardwareKnown: Bool) -> Bool {
        guard hadModel else { return false }
        if previous == .software { return true }
        let wasHardware = previous == .native || previous == .ddc
        let unconfirmed = !previousHardwareKnown || (previous == .ddc && entry.ddcSilent)
        return wasHardware && unconfirmed && entry.userGeneration > 0
    }

    /// Spec: disabled → none; virtual/AirPlay/Sidecar → software; automatic → native, else DDC, else software.
    /// Explicit preferences are honoured when possible, otherwise they fall back like automatic. Only a forced
    /// Hardware preference keeps a DDC channel that never answers reads or keeps rejecting writes.
    func resolveBackend(_ entry: DisplayEntry, preference: BrightnessBackendPreference) -> BrightnessBackend {
        if preference == .disabled { return .none }
        guard entry.isPhysical else { return .software }
        let ddcUsable = entry.ddcAvailable
            && (preference == .hardware || !(entry.ddcUnresponsive || entry.ddcSilent))
        let automatic: BrightnessBackend = entry.canNative ? .native : (ddcUsable ? .ddc : .software)
        switch preference {
        case .automatic: return automatic
        case .native: return entry.canNative ? .native : automatic
        case .hardware: return ddcUsable ? .ddc : automatic
        case .software: return .software
        case .disabled: return .none
        }
    }

    func switchBackend(_ entry: DisplayEntry, to backend: BrightnessBackend, from previous: BrightnessBackend) {
        animator.cancel(entry.id)
        entry.current = entry.target
        if entry.hasModel {
            Log.info(Self.category, "\(displayName(entry)): brightness backend \(previous.label) → \(backend.label)")
        } else {
            Log.info(Self.category, "\(displayName(entry)): brightness backend \(backend.label)")
        }
        entry.backend = backend
        entry.hardwareKnown = backend == .software || backend == .none
        entry.levelEstablished = false
        if backend != previous {
            // A quiet period from a previous backend must not block the new backend's first hardware reading.
            entry.lastUserChange = .distantPast
        }
        entry.lastNativeSent = nil
        entry.desiredDDCRaw = nil
        entry.lastRawSent[.brightness] = nil
        entry.lastRawSentAt[.brightness] = nil
    }

    // MARK: - Waiting for DDC discovery

    /// True once DDC has finished a channel scan that started at or after `entry.createdAt`.
    func ddcScanCovered(_ entry: DisplayEntry) -> Bool {
        guard let ddc = Services.ddc, ddc.hasCompletedInitialScan,
              let scanStart = ddc.lastCompletedScanStart else { return false }
        return scanStart >= entry.createdAt
    }

    /// True when an external physical display fell back to software dimming before a DDC scan covered it, so a
    /// user-originated change should be carried over if late DDC discovery finds a channel.
    func canDeferSoftwareForLateDDC(_ entry: DisplayEntry) -> Bool {
        guard entry.backend == .software, entry.isPhysical, !entry.isBuiltIn, !entry.ddcAvailable,
              Services.ddc != nil else { return false }
        let settings = displaySettings(entry)
        return settings.ddcEnabled && settings.brightnessBackend != .software && !ddcScanCovered(entry)
    }

    func clearPendingUserLevel(_ entry: DisplayEntry) {
        entry.pendingUserLevel = nil
        entry.pendingUserLevelAt = nil
        entry.pendingUserOrigin = nil
    }

    func clearDeferredSoftwareLevel(_ entry: DisplayEntry) {
        entry.deferredSoftwareLevel = nil
        entry.deferredSoftwareLevelAt = nil
    }

    /// True while an external display's backend depends on DDC information that is not there yet: DDC's first
    /// channel scan after launch has not finished, or no scan that started at or after the display appeared has
    /// finished yet (DDCServicing.lastCompletedScanStart; DDCService refreshes every display after each scan). That
    /// wait ends as soon as such a scan finishes, at the latest after `ddcDiscoveryGrace`. Only displays without an
    /// established model wait, so nothing that is already controlled ever flips back.
    func awaitingDDCDiscovery(_ entry: DisplayEntry, settings: DisplaySettings) -> Bool {
        guard !entry.hasModel, entry.isPhysical, !entry.isBuiltIn, !entry.ddcAvailable, settings.ddcEnabled else { return false }
        switch settings.brightnessBackend {
        case .disabled, .software:
            return false
        case .automatic, .native:
            if entry.canNative { return false }
        case .hardware:
            break
        }
        guard let ddc = Services.ddc else { return false }
        if !ddc.hasCompletedInitialScan {
            return Date() < startedAt.addingTimeInterval(Self.initialDDCScanTimeout)
        }
        // A scan that started after this display appeared has finished: it had its chance, no channel means none.
        if ddcScanCovered(entry) { return false }
        return Date() < entry.createdAt.addingTimeInterval(Self.ddcDiscoveryGrace)
    }

    /// Publishes the display as pending (no backend yet, DisplayControlState.isPending) without touching its outputs:
    /// no software dimming, no restore. Brightness requests are kept meanwhile (pendingUserLevel). DDCService calls
    /// refreshAll() after every scan; a deadline check covers the rest.
    private func holdForDDCDiscovery(_ entry: DisplayEntry) {
        if !entry.awaitingDDC {
            entry.awaitingDDC = true
            Log.debug(Self.category, "\(displayName(entry)): waiting for DDC discovery before choosing the brightness control")
        }
        // Shown meanwhile: the level requested during the wait, else the last known (saved) one.
        if entry.pendingUserLevel == nil { setModelTarget(entry, savedBrightness(entry) ?? 1) }
        publish(entry)
        scheduleDiscoveryCheck(entry)
    }

    private func scheduleDiscoveryCheck(_ entry: DisplayEntry) {
        let initialScanDone = Services.ddc?.hasCompletedInitialScan ?? true
        let deadline = initialScanDone
            ? entry.createdAt.addingTimeInterval(Self.ddcDiscoveryGrace)
            : startedAt.addingTimeInterval(Self.initialDDCScanTimeout)
        // Reschedule if an earlier deadline now applies (e.g. a monitor connected during the launch scan transitions
        // from the 10 s initial-scan timeout to its 4 s discovery grace once that scan finishes).
        if let existing = entry.discoveryCheckDeadline, existing <= deadline + 0.05 { return }
        entry.discoveryCheck?.cancel()
        entry.discoveryCheckDeadline = deadline
        let id = entry.id
        let delay = max(0.1, deadline.timeIntervalSinceNow + 0.05)
        let item = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry, self.started, self.entries[id] === entry else { return }
            entry.discoveryCheck = nil
            entry.discoveryCheckDeadline = nil
            guard entry.awaitingDDC else { return }
            if !(Services.ddc?.hasCompletedInitialScan ?? true) {
                Log.info(Self.category, "\(self.displayName(entry)): DDC discovery is taking long; choosing the brightness control without it")
            }
            self.refreshDisplay(id, reason: .manual)
        }
        entry.discoveryCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancelDiscoveryCheck(_ entry: DisplayEntry) {
        entry.discoveryCheck?.cancel()
        entry.discoveryCheck = nil
        entry.discoveryCheckDeadline = nil
    }

    // MARK: - Adopting values per backend

    /// Adopts a native brightness reading (or leaves an unreadable panel's model alone). Returns true when an
    /// existing user change was preserved instead of adopting hardware.
    @discardableResult
    private func adoptNative(_ entry: DisplayEntry, value: Double?) -> Bool {
        entry.levelEstablished = true
        guard let hardware = value else {
            // DisplayServices claims control but could not report the level: keep what we know.
            entry.pendingRestore = false
            if entry.lastNativeSent == nil { entry.hardwareKnown = false }
            if !entry.hasModel { setModelTarget(entry, savedBrightness(entry) ?? 1) }
            return entry.lastUserChange > .distantPast
        }
        // The user is adjusting it right now: their target wins over this (possibly stale) reading.
        if entry.userActive(within: Self.nativeQuietPeriod) || animator.isAnimating(entry.id) {
            return entry.lastUserChange > .distantPast
        }
        let curve = self.curve
        var target = curve.combinedValue(hardware: hardware, software: currentSoftware(entry))
        if entry.pendingRestore {
            entry.pendingRestore = false
            // The system level is left alone; only dimming below the backlight minimum (ours) comes back.
            if let saved = savedBrightness(entry), curve.combined, saved < curve.share, hardware <= BrightnessCurve.hardwareZero {
                target = saved
                Log.info(Self.category, "\(displayName(entry)): restored software-dimmed brightness \(saved.percentString)")
            }
        }
        entry.hardwareKnown = true
        entry.lastNativeSent = hardware
        setModelTarget(entry, target)
        reconcileSoftware(entry)
        levelDidChange(entry, level: entry.target, origin: .external, animated: smoothTransitions)
        return false
    }

    /// Software is never transient here: a display only gets this far once its backend is final (DDC discovery
    /// done, a silent DDC channel confirmed), so a pending restore is applied now.
    private func adoptSoftware(_ entry: DisplayEntry, keepTarget: Bool) {
        entry.hardwareKnown = true
        entry.levelEstablished = true
        if entry.pendingRestore {
            entry.pendingRestore = false
            if let saved = savedBrightness(entry), !entry.userActive(within: 1) {
                animator.cancel(entry.id)
                setModelTarget(entry, saved)
                applyOutputs(entry, saved)
                Log.info(Self.category, "\(displayName(entry)): restored brightness \(saved.percentString)")
                return
            }
        }
        if !keepTarget {
            setModelTarget(entry, curve.combinedValue(software: currentSoftware(entry)))
        }
        reconcileSoftware(entry)
    }

    private func adoptDisabled(_ entry: DisplayEntry) {
        entry.pendingRestore = false
        clearDeferredSoftwareLevel(entry)
        if entry.pendingUserLevel != nil {
            // Brightness control was turned off while a request waited for the backend: it is void (and not saved).
            clearPendingUserLevel(entry)
            entry.dirtyBrightness = false
        }
        animator.cancel(entry.id)
        setModelTarget(entry, 1)
        // Stop dimming a display whose brightness we no longer manage.
        sendSoftware(entry, 1)
    }

    /// Applies the brightness request kept while the backend was being discovered (DisplayEntry.pendingUserLevel)
    /// instead of restoring the saved level or adopting the monitor's own reading. The backend must be chosen and not
    /// `.none`. DDC waits for the first probe (`probed` false keeps it pending; the model shows it already): the probe
    /// reports the monitor's raw range the value is written in, and its reading then never overrides the request.
    /// Returns true when a user-originated request was applied.
    @discardableResult
    func applyPendingUserLevel(_ entry: DisplayEntry, probed: Bool) -> Bool {
        guard let level = entry.pendingUserLevel else { return false }
        let requestedAt = entry.pendingUserLevelAt
        let origin = entry.pendingUserOrigin ?? .user
        entry.pendingRestore = false
        animator.cancel(entry.id)
        setModelTarget(entry, level)
        if entry.backend == .ddc, !probed { return false }
        clearPendingUserLevel(entry)
        // If discovery timed out to software before a DDC scan covered this display, remember a user-originated
        // request so late DDC discovery writes it in the probed range instead of dropping it.
        if origin == .user, canDeferSoftwareForLateDDC(entry) {
            entry.deferredSoftwareLevel = level
            entry.deferredSoftwareLevelAt = requestedAt
        } else {
            clearDeferredSoftwareLevel(entry)
        }
        // A fresh quiet period: readings taken before this write do not undo it.
        noteUserChange(entry)
        applyOutputs(entry, level)
        // For DDC the write is asynchronous: handleDDCWriteResult establishes the level on success or schedules
        // a recovery re-probe on failure, keeping isPending true until then.
        if entry.backend != .ddc { entry.levelEstablished = true }
        entry.dirtyBrightness = true
        scheduleSave(entry)
        Log.info(Self.category, "\(displayName(entry)): applied brightness \(level.percentString), requested while its brightness control was being detected")
        return origin == .user
    }

    // MARK: - DDC probe

    private func startProbe(_ entry: DisplayEntry, token: Int) {
        guard let ddc = Services.ddc else { return }
        let id = entry.id
        let generation = entry.userGeneration
        entry.probeToken = token
        ddc.probe(id) { [weak self] result in
            MainThread.run { self?.handleProbe(result, id: id, token: token, generation: generation) }
        }
    }

    private func handleProbe(_ result: DDCProbeResult, id: DisplayID, token: Int, generation: Int) {
        guard started, let entry = entries[id] else { return }
        if entry.probeToken == token { entry.probeToken = nil }
        // A newer refresh owns this display now; its own probe will report.
        guard entry.refreshToken == token, entry.ddcAvailable else { return }
        let settings = displaySettings(entry)
        let preference = settings.brightnessBackend
        let wasSilent = entry.ddcSilent
        entry.ddcProbed = true
        entry.ddcReadable = result.isReadable
        noteProbeAnswer(entry, answered: Self.answersAnyRead(result), preference: preference)
        if wasSilent, !entry.ddcSilent {
            Log.info(Self.category, "\(displayName(entry)): the monitor answers DDC reads again")
        }
        applyProbedExtras(entry, result: result, settings: settings)

        let backend = resolveBackend(entry, preference: preference)
        if let pending = entry.pendingUserLevel, backend != .none, isPendingSupersededBySync(entry) {
            Log.debug(Self.category, "\(displayName(entry)): discarding pending brightness \(pending.percentString) superseded by brightness sync")
            clearPendingUserLevel(entry)
        }
        let previousUserChange = entry.lastUserChange
        var appliedRequest = false
        var keptUserChange = false
        if backend != entry.backend {
            let previous = entry.backend
            let previousHardwareKnown = entry.hardwareKnown
            if entry.ddcSilent, !wasSilent {
                Log.info(Self.category, "\(displayName(entry)): no answer to any DDC read in two probes; using \(backend.label.lowercased()) brightness (choose Hardware for a write-only monitor)")
            }
            switchBackend(entry, to: backend, from: previous)
            if backend != .software { clearDeferredSoftwareLevel(entry) }
            if entry.pendingUserLevel != nil, backend != .none {
                appliedRequest = applyPendingUserLevel(entry, probed: true)
            } else {
                switch backend {
                case .software:
                    let keepTarget = keepsTarget(entry, hadModel: true, previous: previous,
                                                 previousHardwareKnown: previousHardwareKnown)
                    adoptSoftware(entry, keepTarget: keepTarget)
                    if keepTarget, previousUserChange > .distantPast,
                       !isChangeSupersededBySync(entry, at: previousUserChange) {
                        keptUserChange = true
                    }
                case .none:
                    adoptDisabled(entry)
                case .ddc:
                    // DDC answers again (e.g. the monitor was asleep during the previous probes).
                    if adoptProbedBrightness(entry, result: result, generation: generation, preference: preference),
                       entry.lastUserChange > .distantPast,
                       !isChangeSupersededBySync(entry, at: entry.lastUserChange) {
                        keptUserChange = true
                    }
                case .native:
                    // DisplayServices capability only changes with a refresh, which reads the native level itself.
                    break
                }
            }
        } else if backend == .ddc {
            let checking = entry.ddcSilenceUnconfirmed && preference != .hardware
            if entry.pendingUserLevel != nil {
                // Keep a queued request pending through silence confirmation so probe 2 applies it on whichever
                // backend wins (software or DDC), or drops it if a newer sync update supersedes it.
                if !checking {
                    // The request kept while DDC discovery ran, written now that the monitor's raw range is known; it
                    // wins over the level the monitor just reported.
                    appliedRequest = applyPendingUserLevel(entry, probed: true)
                }
            } else if adoptProbedBrightness(entry, result: result, generation: generation, preference: preference),
                      entry.lastUserChange > .distantPast,
                      !isChangeSupersededBySync(entry, at: entry.lastUserChange) {
                keptUserChange = true
            }
        }
        publish(entry)
        configureTimers()
        updateSyncReadiness(entry, keepingUserLevel: appliedRequest || keptUserChange)
    }

    /// Any VCP code read back means the monitor speaks DDC/CI (brightness may still be write-only).
    static func answersAnyRead(_ result: DDCProbeResult) -> Bool {
        result.isReadable || result.mute != nil || result.inputSource != nil || result.powerMode != nil
    }

    /// Automatic DDC health check. A matched channel only means an I2C path exists: TVs and monitors with DDC/CI
    /// turned off accept writes and ignore them. When two probes, at least `ddcConfirmDelay` apart, get no answer
    /// to any read, automatic detection gives up on DDC (software dimming); forcing Hardware keeps it for
    /// write-only monitors. Any answer clears the verdict. Every refresh probes again; a confirming probe is
    /// scheduled after the first silent one, so the decision does not wait for an unrelated refresh. A monitor
    /// that has answered before is never judged silent: it is only asleep or busy (e.g. still waking up).
    private func noteProbeAnswer(_ entry: DisplayEntry, answered: Bool, preference: BrightnessBackendPreference) {
        guard !answered else {
            entry.ddcAnswered = true
            entry.ddcSilentSince = nil
            entry.ddcSilent = false
            cancelDDCRecheck(entry)
            return
        }
        guard !entry.ddcAnswered else { return }
        let now = Date()
        guard let since = entry.ddcSilentSince else {
            entry.ddcSilentSince = now
            if preference != .hardware { scheduleDDCRecheck(entry, after: Self.ddcConfirmDelay) }
            return
        }
        let waited = now.timeIntervalSince(since)
        if waited >= Self.ddcConfirmDelay - 0.5 {
            entry.ddcSilent = true
        } else if preference != .hardware {
            // Probed again too soon after the first silent probe (another refresh): confirm on schedule.
            scheduleDDCRecheck(entry, after: Self.ddcConfirmDelay - waited)
        }
    }

    /// Re-probes the display after `delay` (keeps an earlier schedule). A probe already running reports instead.
    func scheduleDDCRecheck(_ entry: DisplayEntry, after delay: TimeInterval) {
        guard entry.ddcRecheck == nil else { return }
        let id = entry.id
        let item = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry, self.started, self.entries[id] === entry else { return }
            entry.ddcRecheck = nil
            guard entry.ddcAvailable, !entry.probeInFlight else { return }
            self.refreshDisplay(id, reason: .manual)
        }
        entry.ddcRecheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, delay), execute: item)
    }

    func cancelDDCRecheck(_ entry: DisplayEntry) {
        entry.ddcRecheck?.cancel()
        entry.ddcRecheck = nil
    }

    /// Adopts the probed DDC brightness reading (or settles a write-only / unconfirmed channel). Returns true when
    /// a user change on the current DDC backend is preserved (including one made before a superseded or
    /// silence-confirming probe), so sync does not overwrite it when this probe establishes `levelEstablished`.
    @discardableResult
    private func adoptProbedBrightness(_ entry: DisplayEntry, result: DDCProbeResult, generation: Int,
                                       preference: BrightnessBackendPreference) -> Bool {
        let hadUserChange = entry.lastUserChange > .distantPast
        if let value = result.brightness, value.max > 0 {
            let wasHardwareKnown = entry.hardwareKnown
            let expectedRaw = entry.lastRawSent[.brightness]
            if adoptDDCReading(entry, value: value, generation: generation) {
                entry.levelEstablished = true
                return hadUserChange && wasHardwareKnown && expectedRaw == value.current
            } else if entry.hardwareKnown {
                entry.levelEstablished = true
                return hadUserChange
            } else if entry.desiredDDCRaw == nil, !animator.isAnimating(entry.id) {
                // Reading skipped (e.g. quiet period or overlapping change) before any DDC write reconciled this
                // backend: keep levelEstablished false and re-probe once the quiet period passes so hardware state
                // and software dimming do not stay stuck.
                let remaining = Self.ddcQuietPeriod - Date().timeIntervalSince(entry.lastUserChange) + 0.1
                scheduleDDCRecheck(entry, after: max(0.5, remaining))
            }
            return false
        }
        // A silent channel still waiting for its confirming probe may end up on software dimming: the backend is
        // not final, so the restore waits for whichever backend it becomes.
        let checking = entry.ddcSilenceUnconfirmed && preference != .hardware
        // Write-only monitor: the hardware level is unknown. Show the saved value, write nothing.
        if entry.pendingRestore {
            if !checking { entry.pendingRestore = false }
            if entry.userGeneration == generation, !entry.userActive(within: 1), let saved = savedBrightness(entry) {
                setModelTarget(entry, saved)
            }
        }
        if entry.lastRawSent[.brightness] == nil { entry.hardwareKnown = false }
        // A level read on earlier probes stays valid while a missed probe is being double-checked.
        entry.levelEstablished = entry.levelEstablished || !checking
        if !checking, !entry.reportedWriteOnly {
            entry.reportedWriteOnly = true
            Log.info(Self.category, "\(displayName(entry)): DDC brightness cannot be read; the current level is unknown until it is set")
        }
        return !checking && hadUserChange
            && (entry.hardwareKnown || entry.desiredDDCRaw != nil || animator.isAnimating(entry.id))
    }

    private func applyProbedExtras(_ entry: DisplayEntry, result: DDCProbeResult, settings: DisplaySettings) {
        let writeOnly = !result.isReadable && result.assumedWritable
        let userBusy = entry.extrasActive(within: Self.ddcQuietPeriod)
        if let brightness = result.brightness, brightness.max > 0 {
            entry.ddcBrightnessMax = brightness.max
        }
        if let contrast = result.contrast, contrast.max > 0 {
            entry.ddcContrastMax = contrast.max
            if !userBusy {
                entry.contrast = contrast.normalized
                entry.noteRaw(contrast.current, for: .contrast)
            }
        } else if writeOnly {
            entry.contrast = entry.contrast ?? settings.savedContrast ?? 0.5
        } else {
            entry.contrast = nil
        }
        if let volume = result.volume, volume.max > 0 {
            entry.ddcVolumeMax = volume.max
            // During an emulated mute the hardware sits at 0; keep the remembered level.
            if !userBusy, entry.volumeBeforeMute == nil {
                entry.volume = volume.normalized
                entry.noteRaw(volume.current, for: .audioVolume)
            }
        } else if writeOnly {
            entry.volume = entry.volume ?? settings.savedVolume ?? 0.5
        } else {
            entry.volume = nil
        }
        // MCCS mute: 1 = muted, 2 = unmuted. Anything else means the code is not really implemented.
        if let mute = result.mute, mute.current == 1 || mute.current == 2 {
            entry.muteSupported = true
            if !userBusy { entry.isMuted = mute.current == 1 }
            entry.volumeBeforeMute = nil
        } else {
            entry.muteSupported = false
            entry.isMuted = entry.volume == nil ? nil : (entry.volumeBeforeMute != nil)
        }
        if let input = result.inputSource {
            entry.inputSource = DDCScale.normalizedInputSource(input.current)
        }
    }

    /// Adopts a probed DDC brightness reading. Returns true when adopted and software dimming was reconciled; false
    /// when skipped because a user change or animation is active.
    @discardableResult
    private func adoptDDCReading(_ entry: DisplayEntry, value: VCPValue, generation: Int) -> Bool {
        entry.ddcBrightnessMax = value.max
        // The user changed it while we were reading: keep their value.
        guard entry.userGeneration == generation, !entry.userActive(within: Self.ddcQuietPeriod),
              !animator.isAnimating(entry.id) else { return false }
        let curve = self.curve
        let hardware = ddcRange(entry).hardware(for: value.current)
        var target = curve.combinedValue(hardware: hardware, software: currentSoftware(entry))
        if entry.pendingRestore {
            entry.pendingRestore = false
            // Hardware at its minimum and the saved value inside the software share: bring the dimming back.
            if let saved = savedBrightness(entry), curve.combined, saved < curve.share, hardware <= BrightnessCurve.hardwareZero {
                target = saved
                Log.info(Self.category, "\(displayName(entry)): restored software-dimmed brightness \(saved.percentString)")
            }
        }
        entry.hardwareKnown = true
        entry.noteRaw(value.current, for: .brightness)
        entry.desiredDDCRaw = value.current
        setModelTarget(entry, target)
        reconcileSoftware(entry)
        levelDidChange(entry, level: entry.target, origin: .external, animated: smoothTransitions)
        return true
    }

    // MARK: - Display list changes

    func handleDisplaysChanged(_ change: DisplayChange) {
        guard started else { return }
        let online = Set(change.current.map(\.id))
        for id in Array(entries.keys) where !online.contains(id) { removeEntry(id) }
        for info in change.current {
            if let entry = entries[info.id] {
                let previousKind = entry.kind
                entry.update(from: info)
                // Known before only through the CoreGraphics fallback (early launch): re-detect with the real kind.
                if entry.kind != previousKind { refreshDisplay(info.id, reason: .manual) }
            } else {
                refreshDisplay(info.id, reason: .connected)
            }
        }
        // EDR headroom can change with mode / HDR changes.
        refreshXDRAll(clamp: false)
    }

    func removeEntry(_ id: DisplayID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        animator.cancel(id)
        entry.saveDebouncer.cancel()
        entry.ddcRecheck?.cancel()
        entry.ddcRecheck = nil
        cancelDiscoveryCheck(entry)
        flushSave(entry)
        storeSnapshot(nil, for: id)
        AppState.shared.mutate { $0.controls[id] = nil }
        if entry.isBuiltIn { lastBuiltInLevel = nil }
        // The source went away: its targets are realigned when it is back.
        if syncState.sourceID == id { syncState = SyncState() }
        configureTimers()
        Log.debug(Self.category, "Stopped tracking display \(id)")
    }

    // MARK: - XDR state

    /// Re-reads the XDR boost and its maximum from ColorServicing. Returns true when something changed.
    @discardableResult
    func refreshXDR(_ entry: DisplayEntry) -> Bool {
        guard let color = Services.color else { return false }
        let maxBoost = max(1, color.maxXDRBoost(for: entry.id))
        let boost = max(1, color.xdrBoost(for: entry.id))
        let changed = abs(maxBoost - entry.maxXDRBoost) > 0.0001 || abs(boost - entry.xdrBoost) > 0.0001
        entry.maxXDRBoost = maxBoost
        entry.xdrBoost = boost
        return changed
    }

    func refreshXDRAll(clamp: Bool) {
        guard started else { return }
        for entry in entries.values {
            refreshXDR(entry)
            if clamp, entry.xdrBoost > entry.maxXDRBoost + 0.0001 { setXDR(entry, entry.maxXDRBoost) }
            publish(entry)
        }
    }
}

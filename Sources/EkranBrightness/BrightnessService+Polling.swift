import Foundation
import EkranCore

/// Keeping the model in sync with changes made outside Ekran (macOS brightness keys, ambient light sensor,
/// monitor OSD buttons) and brightness sync between displays.
extension BrightnessService {
    /// Base tick of the native poll timer. Displays whose fresh level other decisions depend on are read on every
    /// tick (see needsFastNativePoll), every other native display every `nativeSlowTicks` ticks (~1.5 s).
    static let nativePollInterval: TimeInterval = 0.5
    static let nativeSlowTicks = 3
    /// After a detected change the display is read again this soon: changes come in bursts (key presses, ambient
    /// light ramps).
    static let nativeFollowUpDelay: TimeInterval = 0.15
    /// Readings jitter: a sync source read back from the hardware must move more than this to be passed on.
    static let syncReadingThreshold = 0.01
    /// Levels closer than this count as equal for sync.
    static let syncLevelEpsilon = 0.0005

    var smoothTransitions: Bool { SettingsStore.shared.settings.brightness.smoothTransitions }

    // MARK: - Timers

    /// Creates or removes poll timers depending on the current displays and settings.
    func configureTimers() {
        guard started else { return }
        let hasNative = entries.values.contains { $0.backend == .native }
        if hasNative {
            if pollTimer == nil {
                pollTimer = makeTimer(interval: Self.nativePollInterval) { [weak self] in self?.pollTick() }
            }
        } else if let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }

        let configured = SettingsStore.shared.settings.brightness.ddcPollInterval
        let wantsDDC = configured > 0 && entries.values.contains { $0.backend == .ddc && $0.ddcReadable }
        let interval = max(1, configured)
        if wantsDDC {
            if ddcPollTimer == nil || abs(ddcPollTimerInterval - interval) > 0.001 {
                ddcPollTimer?.invalidate()
                ddcPollTimer = makeTimer(interval: interval) { [weak self] in self?.pollDDC() }
                ddcPollTimerInterval = interval
            }
        } else if let timer = ddcPollTimer {
            timer.invalidate()
            ddcPollTimer = nil
        }
    }

    private func makeTimer(interval: TimeInterval, _ action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: - Native polling

    private func pollTick() {
        guard started else { return }
        pollTickCount &+= 1
        let slowTick = pollTickCount % Self.nativeSlowTicks == 0
        let settings = SettingsStore.shared.settings
        for entry in entries.values where entry.backend == .native {
            if slowTick || needsFastNativePoll(entry, settings: settings) { pollNative(entry, periodic: true) }
        }
    }

    /// Native displays read on every tick, because a decision depends on their fresh level: the sync source while
    /// sync is on (its targets follow it), and XDR-capable displays whose published level the keyboard's event tap
    /// uses to decide whether a brightness key continues into the XDR range (media keys handled, XDR in the unified
    /// range and allowed for the display) or must leave an active boost.
    private func needsFastNativePoll(_ entry: DisplayEntry, settings: AppSettings) -> Bool {
        if settings.brightness.syncFromBuiltIn, isConfiguredSyncSource(entry) { return true }
        guard entry.supportsXDR else { return false }
        if entry.xdrBoost > 1.0001 { return true }
        return settings.keyboard.mediaKeysEnabled && settings.brightness.xdrInUnifiedRange
            && (settings.displays[entry.key] ?? DisplaySettings()).xdrAllowed
    }

    /// `periodic` reads (the poll timer) run at a low priority; reads someone waits for (follow-ups of a detected
    /// change, re-reads after a system key press) do not.
    private func pollNative(_ entry: DisplayEntry, periodic: Bool) {
        guard !entry.readInFlight, !animator.isAnimating(entry.id), !entry.userActive(within: Self.nativeQuietPeriod),
              !nativeIO.hasPendingWrite(entry.id) else { return }
        entry.readInFlight = true
        let id = entry.id
        let generation = entry.userGeneration
        nativeIO.read(id, periodic: periodic) { [weak self] value in
            self?.handleNativePoll(id: id, value: value, generation: generation)
        }
    }

    private func handleNativePoll(id: DisplayID, value: Double?, generation: Int) {
        guard let entry = entries[id] else { return }
        entry.readInFlight = false
        let rereadRequested = entry.rereadRequested
        entry.rereadRequested = false
        guard started, entry.backend == .native else { return }
        if let hardware = value, entry.userGeneration == generation, !animator.isAnimating(id),
           !entry.userActive(within: Self.nativeQuietPeriod), adoptNativeReading(entry, hardware) {
            scheduleFollowUpRead(entry)
        } else if rereadRequested {
            // This read may have been taken before the change the re-read was asked for.
            pollNative(entry, periodic: false)
        }
    }

    /// BrightnessServicing.rereadNativeLevel: macOS itself handled a brightness key for a native display. Reads the
    /// level now (no capability query, no backend re-detection, no DDC probe) and publishes it if it changed.
    func rereadNative(_ requestedID: DisplayID) {
        guard started, let entry = entries[resolveTarget(requestedID)], entry.backend == .native else { return }
        if entry.readInFlight {
            entry.rereadRequested = true
        } else {
            pollNative(entry, periodic: false)
        }
    }

    /// Adopts a native level read outside a refresh (poll, re-read after a rejected write). Returns true when it
    /// differed from the model.
    @discardableResult
    func adoptNativeReading(_ entry: DisplayEntry, _ hardware: Double) -> Bool {
        let curve = self.curve
        let expected = curve.split(entry.target, backend: .native).hardware ?? hardware
        guard !entry.hardwareKnown || abs(expected - hardware) > 0.004 else { return false }
        let target = curve.combinedValue(hardware: hardware, software: currentSoftware(entry))
        Log.debug(Self.category, "\(displayName(entry)): system brightness changed to \(hardware.percentString)")
        entry.hardwareKnown = true
        entry.lastNativeSent = hardware
        setModelTarget(entry, target)
        reconcileSoftware(entry)
        publish(entry)
        levelDidChange(entry, level: entry.target, origin: .external, animated: smoothTransitions)
        return true
    }

    private func scheduleFollowUpRead(_ entry: DisplayEntry) {
        guard !entry.followUpReadScheduled else { return }
        entry.followUpReadScheduled = true
        let id = entry.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nativeFollowUpDelay) { [weak self, weak entry] in
            guard let self, let entry, self.started, self.entries[id] === entry else { return }
            entry.followUpReadScheduled = false
            if entry.backend == .native { self.pollNative(entry, periodic: false) }
        }
    }

    // MARK: - DDC polling (BrightnessSettings.ddcPollInterval)

    private func pollDDC() {
        guard started, let ddc = Services.ddc else { return }
        for entry in entries.values where entry.backend == .ddc && entry.ddcReadable {
            guard !entry.readInFlight, !entry.probeInFlight, !animator.isAnimating(entry.id),
                  !entry.userActive(within: Self.ddcQuietPeriod) else { continue }
            entry.readInFlight = true
            let id = entry.id
            let generation = entry.userGeneration
            ddc.read(.brightness, for: id) { [weak self] result in
                MainThread.run { self?.handleDDCPoll(id: id, result: result, generation: generation) }
            }
        }
    }

    private func handleDDCPoll(id: DisplayID, result: Result<VCPValue, DDCError>, generation: Int) {
        guard let entry = entries[id] else { return }
        entry.readInFlight = false
        guard started, case .success(let value) = result, value.max > 0, entry.backend == .ddc,
              entry.userGeneration == generation, !animator.isAnimating(id),
              !entry.userActive(within: Self.ddcQuietPeriod) else { return }
        entry.ddcBrightnessMax = value.max
        if entry.hardwareKnown, entry.lastRawSent[.brightness] == value.current { return }
        let hardware = ddcRange(entry).hardware(for: value.current)
        let target = curve.combinedValue(hardware: hardware, software: currentSoftware(entry))
        Log.debug(Self.category, "\(displayName(entry)): DDC brightness changed on the monitor (raw \(value.current)/\(value.max))")
        entry.hardwareKnown = true
        entry.noteRaw(value.current, for: .brightness)
        entry.desiredDDCRaw = value.current
        setModelTarget(entry, target)
        reconcileSoftware(entry)
        let established = !entry.levelEstablished
        if established {
            entry.levelEstablished = true
            if !entry.ddcSilenceUnconfirmed && !entry.ddcSilent { cancelDDCRecheck(entry) }
        }
        publish(entry)
        if established { updateSyncReadiness(entry) }
        levelDidChange(entry, level: entry.target, origin: .external, animated: smoothTransitions)
    }

    // MARK: - Level changes

    /// Every change of a display's combined level ends here: user and keyboard changes, sync, and readings of
    /// changes made outside Ekran. Fires AppEvents.builtInBrightnessChanged for the built-in display and lets the
    /// sync targets follow the sync source. Sync-originated changes are never passed on (no loops).
    func levelDidChange(_ entry: DisplayEntry, level: Double, origin: ChangeOrigin, animated: Bool) {
        if entry.isBuiltIn { announceBuiltInLevel(level) }
        guard origin != .sync, let source = syncSource(), source === entry else { return }
        followSource(source, level: level, animated: animated, threshold: origin == .external ? Self.syncReadingThreshold : Self.syncLevelEpsilon)
    }

    /// AppEvents.builtInBrightnessChanged when the built-in level moved by more than 1 % (the first observation is
    /// only remembered).
    private func announceBuiltInLevel(_ level: Double) {
        guard let last = lastBuiltInLevel else {
            lastBuiltInLevel = level
            return
        }
        guard abs(last - level) > 0.01 else { return }
        lastBuiltInLevel = level
        AppEvents.shared.builtInBrightnessChanged.send(level)
    }

    // MARK: - Brightness sync (BrightnessSettings.syncFromBuiltIn = on, syncSource, syncTargets)

    /// Whether `entry` is the display configured as sync source (BrightnessSettings.syncSource, nil = built-in).
    func isConfiguredSyncSource(_ entry: DisplayEntry) -> Bool {
        if AppState.shared.hiDPIHelperIDs.contains(entry.id) { return false }
        if let key = SettingsStore.shared.settings.brightness.syncSource { return entry.key == key }
        return entry.isBuiltIn
    }

    /// The display the others follow: sync is on and the source is online with an established level.
    func syncSource() -> DisplayEntry? {
        guard SettingsStore.shared.settings.brightness.syncFromBuiltIn else { return nil }
        return entries.values.first { $0.syncReady && isConfiguredSyncSource($0) }
    }

    /// Whether `entry` is configured to follow `source` (ignoring `syncReady`, so displays still awaiting discovery
    /// or probing can be checked against the same target rules as `syncTargets(for:)`).
    func isConfiguredSyncTarget(_ entry: DisplayEntry, for source: DisplayEntry) -> Bool {
        guard entry !== source, entry.key != source.key,
              !AppState.shared.hiDPIHelperIDs.contains(entry.id) else { return false }
        guard let wanted = SettingsStore.shared.settings.brightness.explicitSyncTargets(excluding: source.key) else {
            return true
        }
        return wanted.contains(entry.key)
    }

    /// True when brightness sync is on, `entry` is a target of the active sync source, and a sync update newer than
    /// `requestedAt` has already happened — so the change should yield to sync.
    func isChangeSupersededBySync(_ entry: DisplayEntry, at requestedAt: Date?) -> Bool {
        guard let requestedAt,
              let source = syncSource(),
              syncState.sourceID == source.id,
              let syncedAt = syncState.updatedAt,
              syncedAt > requestedAt else { return false }
        return isConfiguredSyncTarget(entry, for: source)
    }

    /// True when brightness sync is on, `entry` is a target of the active sync source, and a sync update newer than
    /// `entry.pendingUserLevelAt` has already happened — so the pending request should be dropped in favor of sync.
    func isPendingSupersededBySync(_ entry: DisplayEntry) -> Bool {
        isChangeSupersededBySync(entry, at: entry.pendingUserLevelAt)
    }

    /// The displays listed in BrightnessSettings.syncTargets, or every other display with a brightness backend, read
    /// with BrightnessSettings.explicitSyncTargets (the same rule as the Settings UI: the source is never a target,
    /// so a list holding nothing else means every other display). Displays that are offline, have no backend or are
    /// still being detected are skipped (they catch up once ready). HiDPI helpers are never targets: they are not
    /// displays of their own (their physical panel is).
    func syncTargets(for source: DisplayEntry) -> [DisplayEntry] {
        entries.values.filter { $0.syncReady && isConfiguredSyncTarget($0, for: source) }
    }

    /// Passes a level of the source on to its targets when it moved by more than `threshold` since the last one.
    private func followSource(_ source: DisplayEntry, level: Double, animated: Bool, threshold: Double) {
        if syncState.sourceID != source.id { syncState = SyncState(sourceID: source.id, level: nil) }
        if let last = syncState.level, abs(last - level) <= threshold { return }
        syncState.level = level
        syncState.updatedAt = Date()
        applySyncLevel(level, to: syncTargets(for: source), animated: animated, source: source)
    }

    /// Brings every target to the source's level: sync turned on, its source or targets changed, or the source
    /// (re)appeared. Without a usable source nothing is followed until one shows up.
    func alignSyncTargets() {
        guard let source = syncSource() else {
            syncState = SyncState()
            return
        }
        syncState = SyncState(sourceID: source.id, level: source.target, updatedAt: Date())
        applySyncLevel(source.target, to: syncTargets(for: source), animated: smoothTransitions, source: source)
    }

    /// Applies the source's combined level as each target's unified level (an XDR boost on a target ends, like any
    /// level of 100 % or less). Targets already there are left alone unless their hardware level is still unknown.
    private func applySyncLevel(_ level: Double, to targets: [DisplayEntry], animated: Bool, source: DisplayEntry) {
        var synced = 0
        for target in targets where (target.usesHardware && !target.hardwareKnown) || abs(target.unifiedLevel - level) > Self.syncLevelEpsilon {
            applyLevel(level, to: target.id, animated: animated, origin: .sync)
            synced += 1
        }
        if synced > 0 {
            Log.debug(Self.category, "Synced \(synced) display(s) to \(displayName(source)) at \(level.percentString)")
        }
    }

    /// Called after a refresh or probe: a display that just got (or lost) an established level joins sync. A source
    /// that appears realigns its targets; a target that appears takes the source's level (instead of keeping its
    /// own restored one), unless `keepingUserLevel`: its level was just set by a request made while its backend was
    /// being detected. That request stays until the source changes, as it would have if the display had been ready
    /// when it was made.
    func updateSyncReadiness(_ entry: DisplayEntry, keepingUserLevel: Bool = false) {
        let ready = entry.levelEstablished && entry.backend != .none && !entry.awaitingDDC
        guard ready != entry.syncReady else { return }
        entry.syncReady = ready
        guard SettingsStore.shared.settings.brightness.syncFromBuiltIn else { return }
        if isConfiguredSyncSource(entry) {
            alignSyncTargets()
        } else if ready, !keepingUserLevel, let source = syncSource(),
                  syncTargets(for: source).contains(where: { $0 === entry }) {
            applySyncLevel(source.target, to: [entry], animated: smoothTransitions, source: source)
        }
    }

    // MARK: - System events

    /// Monitors may come back from sleep with different values; re-read once they settled.
    func handleWake() {
        guard started else { return }
        wakeDebouncer.call { [weak self] in
            guard let self, self.started else { return }
            Log.debug(Self.category, "Re-reading brightness after wake")
            self.refreshAllNow(reason: .wake)
            // A channel judged silent may only have been asleep: probe it once more when the monitor has settled.
            for entry in self.entries.values where entry.ddcSilent && entry.ddcAvailable {
                self.scheduleDDCRecheck(entry, after: Self.ddcWakeRecheckDelay)
            }
        }
    }

    func screenParametersChanged() {
        guard started else { return }
        screenParametersDebouncer.call { [weak self] in self?.refreshXDRAll(clamp: false) }
    }
}

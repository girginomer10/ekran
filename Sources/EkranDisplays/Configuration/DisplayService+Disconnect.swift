import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

/// The persisted list of soft-disconnected displays (disconnected.json).
struct DisconnectedDisplaysFile: Codable {
    var entries: [DisconnectedDisplay]
    /// True when the session that wrote the file ended with a normal quit (stop()). Cleared at launch, so after a
    /// crash it is false and the next launch reconnects the entries.
    var cleanQuit: Bool

    init(entries: [DisconnectedDisplay] = [], cleanQuit: Bool = false) {
        self.entries = entries
        self.cleanQuit = cleanQuit
    }

    private enum CodingKeys: String, CodingKey { case entries, cleanQuit }

    init(from decoder: Decoder) throws {
        // Earlier versions stored the bare array (and had no clean-quit marker).
        if let legacy = try? decoder.singleValueContainer().decode([DisconnectedDisplay].self) {
            entries = legacy
            cleanQuit = false
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decodeIfPresent([DisconnectedDisplay].self, forKey: .entries) ?? []
        cleanQuit = try container.decodeIfPresent(Bool.self, forKey: .cleanQuit) ?? false
    }
}

/// Main-thread state of the disconnect safety net (DisplayService.checkDisconnectSafetyNet). `init` does no work.
final class DisconnectSafetyNet {
    /// The debounced re-check or back-off retry: a run-loop timer in the common modes, like every safety net.
    var timer: Timer?
    /// Monotonic uptime (`ProcessInfo.processInfo.systemUptime`) when the current settle timer is scheduled to fire
    /// (nil when no settle timer is pending or while retrying).
    var scheduledFireDate: TimeInterval?
    /// Monotonic uptime when the pending settle re-check was first scheduled (later refreshes postpone it, up to a limit).
    var scheduledSince: TimeInterval?
    /// Between NSWorkspace screensDidSleep and screensDidWake (also cleared on didWake and sessionDidBecomeActive):
    /// displays may drop off the online list while they sleep, which is not "no display left".
    var screensAsleep = false
    /// True while this login session is not on the console (Fast User Switching / LoginWindow): the safety net pauses
    /// so an off-console session never acts on another session's display state.
    var sessionInactive = false
    /// Monotonic uptime when the current post-wake / session-active grace sequence started, capping repeated wake
    /// extensions to `wakeGraceMaximumWait`.
    var wakeGraceSince: TimeInterval?
    /// Earliest monotonic uptime the safety net may reconnect after a screen wake, system wake or session activation,
    /// so slow-waking monitors can re-enumerate without undoing a deliberate disconnect.
    var wakeGraceUntil: TimeInterval = 0
    /// Back-off retry index after a failed reconnect attempt (0 before the first retry).
    var retryAttempt = 0
    /// The disconnected displays currently being retried with back-off (nil when not retrying).
    var retryFor: Set<DisplayID>?
    /// The disconnected displays that still could not be reconnected after every retry failed: not tried again until
    /// re-armed (wake, session active, disconnected set change, wired display return, start, or explicit reconnect).
    var failedFor: Set<DisplayID>?
    /// Set while the re-check refreshes the topology: the refresh then records its verdict instead of scheduling.
    var isRechecking = false
    var recheckVerdict = false

    init() {}
}

/// Soft disconnect: CGSConfigureDisplayEnabled(false) for the session.
/// Disconnected displays are persisted (disconnected.json) so a crashed or killed app can bring them back on
/// the next launch — otherwise they would stay dark until logout/reboot. While Ekran runs, a safety net reconnects
/// them when no built-in or external display is left (checkDisconnectSafetyNet).
extension DisplayService {
    /// Grace period before an entry may be considered "reconnected by someone else" (the window server and
    /// NSScreen need a moment to settle after a disconnect).
    private static let reconcileGracePeriod: TimeInterval = 5
    /// The safety net acts once "no wired display left" has held this long without another refresh (brief HDR, mode
    /// or dock re-handshakes settle first)...
    private static let safetyNetDelay: TimeInterval = 4
    /// ...but refreshes postpone it for at most this long (unless a post-wake grace window extends further).
    private static let safetyNetMaximumWait: TimeInterval = 8
    /// Post-wake grace windows so monitors that drop off during sleep and take several seconds to train their link
    /// do not trigger a false reconnect (a monitor unplugged during sleep is still rescued once the grace ends).
    static let wakeGraceAfterScreenWake: TimeInterval = 8
    static let wakeGraceAfterSystemWake: TimeInterval = 10
    /// Maximum total post-wake / session-active grace across repeated wakes so a wake loop cannot postpone rescue forever.
    private static let wakeGraceMaximumWait: TimeInterval = 20
    /// Back-off delays for retries after a failed safety-net reconnect (5 attempts total over ~49 s).
    private static let safetyNetRetryDelays: [TimeInterval] = [2, 5, 12, 30]
    /// Short deferral when a safety-net timer fires while `performRefresh` is already on the stack.
    private static let safetyNetBusyDelay: TimeInterval = 1

    public func disconnect(_ id: DisplayID) throws {
        // The shared disconnect rule, the HiDPI and virtual screen state (AppState) and the settings are main-thread
        // state; the HiDPI teardown below must also finish before the panel is disabled.
        try MainThread.sync { Result { try disconnectOnMain(id) } }.get()
    }

    private func disconnectOnMain(_ id: DisplayID) throws {
        let state = AppState.shared
        let label = displayLabel(id)

        // Ekran's own virtual screens belong to the virtual screen service. Disconnecting them there keeps its state
        // (the Virtual Screens switch, the menu) consistent instead of leaving a disabled screen it still reports as
        // connected. (A screen the service does not know falls through to the soft disconnect below.)
        if state.isOwnVirtualScreen(id), let virtualScreens = Services.virtualScreens,
           let configID = state.connectedVirtualScreens.first(where: { $0.value == id })?.key
               ?? virtualScreens.config(forDisplay: id)?.id {
            Log.info(Self.category, "Disconnecting virtual screen \(label) [\(id)]")
            virtualScreens.disconnect(configID)
            return
        }

        guard EKHasConfigureDisplayEnabled() else {
            throw EkranError("Disconnecting displays is not supported on this version of macOS.")
        }
        guard Self.isOnline(id) else { throw EkranError("\(label) is not connected.") }
        if disconnectedStore.read({ $0.contains { $0.id == id } }), CGDisplayIsActive(id) != 1 {
            Log.debug(Self.category, "\(label) is already disconnected")
            return
        }
        // The one rule shared with the menu, Settings and automation: at least one other dependable (wired) display
        // stays.
        if let reason = state.disconnectBlockReason(for: id) { throw EkranError(reason) }

        // A mode waiting for confirmation runs for the session only: disabled in it, the display could come back in it
        // long after its countdown (when it is reconnected or Ekran quits). Revert it first (the panel's and its HiDPI
        // helper's).
        let physical = state.physicalDisplay(for: id)
        let related = Set([id, physical] + [state.hiDPIMirrors[physical]].compactMap { $0 })
        for pendingID in related.sorted() where pendingModes.entries[pendingID] != nil {
            revertPendingBeforeDisconnect(pendingID)
        }

        let info = display(id: id)
        guard let key = key(for: id) else { throw EkranError("\(label) is not connected.") }
        let entry = DisconnectedDisplay(id: id, key: key, name: info?.name ?? label)

        // HiDPI mirroring: tear the helper down first, so the panel gets the main display role back and the helper
        // is released instead of lingering as an invisible (often main) desktop. Turning HiDPI off clears its
        // preference; the preference is put back once the display is listed as disconnected (the virtual screen
        // service skips listed displays), so HiDPI returns when the display is reconnected.
        let hiDPIPreference = SettingsStore.shared.displaySettings(for: key).hiDPIMirror
        var releasedHiDPI = false
        if state.hiDPIMirrors[id] != nil, let virtualScreens = Services.virtualScreens {
            Log.info(Self.category, "\(label): releasing its HiDPI helper before disconnecting")
            virtualScreens.disableHiDPIMirror(for: id)
            releasedHiDPI = true
        }

        do {
            try performConfiguration(.forSession) { config in
                try check(EKConfigureDisplayEnabled(config, id, false), "disable the display")
            }
        } catch {
            // Still connected: with its preference back, the virtual screen service re-enables HiDPI.
            if releasedHiDPI { restoreHiDPIPreference(hiDPIPreference, for: key) }
            throw describeFailure(error, "Could not disconnect \(label)")
        }
        disconnectedStore.write { list in
            list.removeAll { $0.id == id || $0.key == entry.key }
            list.append(entry)
        }
        persistDisconnected()
        if releasedHiDPI { restoreHiDPIPreference(hiDPIPreference, for: key) }
        Log.info(Self.category, "Disconnected \(label) [\(id)]")
        refreshAfterChange("disconnect")
    }

    /// Puts back the HiDPI preference that disableHiDPIMirror cleared. Main thread.
    private func restoreHiDPIPreference(_ preference: HiDPIMirrorConfig?, for key: DisplayKey) {
        SettingsStore.shared.updateDisplay(key) { $0.hiDPIMirror = preference }
    }

    public func reconnect(_ id: DisplayID) throws {
        try MainThread.sync { Result { try reconnectOnMain(id) } }.get()
    }

    private func reconnectOnMain(_ id: DisplayID) throws {
        let entry: DisconnectedDisplay
        if let stored = disconnectedStore.read({ $0.first { $0.id == id } }) {
            entry = stored
        } else {
            // Not disconnected by Ekran (e.g. disabled by another app): only an online display can be re-enabled.
            guard let key = key(for: id) else { throw EkranError("\(displayLabel(id)) is not connected.") }
            entry = DisconnectedDisplay(id: id, key: key, name: displayLabel(id))
        }
        if !isStopping {
            rearmDisconnectSafetyNet()
        }
        let failures = reconnectEntries([entry], refreshAfter: true)
        if let failure = failures.first {
            if !isStopping, isRunning, !disconnectedStore.read({ $0.isEmpty }) {
                scheduleRefresh(reason: "reconnect")
            }
            throw failure.error
        }
    }

    public func reconnectAll() {
        MainThread.sync { reconnectAllOnMain() }
    }

    private func reconnectAllOnMain() {
        let entries = disconnectedStore.snapshot
        guard !entries.isEmpty else { return }
        if !isStopping {
            rearmDisconnectSafetyNet()
        }
        let failures = reconnectEntries(entries, refreshAfter: true)
        guard !isStopping else { return }
        if isRunning, !disconnectedStore.read({ $0.isEmpty }) {
            scheduleRefresh(reason: "reconnect")
        }
        if let first = stillDisconnected(failures).first {
            AppState.shared.report(first.error, context: "Reconnect displays")
        }
    }

    // MARK: - Implementation

    /// Re-enables `entries` (one transaction when possible, then one by one). Entries that were reconnected,
    /// or whose display no longer exists, are removed from the persisted list.
    @discardableResult
    func reconnectEntries(_ entries: [DisconnectedDisplay], refreshAfter: Bool) -> [(entry: DisconnectedDisplay, error: EkranError)] {
        guard !entries.isEmpty else { return [] }
        guard EKHasConfigureDisplayEnabled() else {
            let error = EkranError("Reconnecting displays is not supported on this version of macOS.")
            return entries.map { ($0, error) }
        }

        var reconnected: [DisconnectedDisplay] = []
        var failures: [(entry: DisconnectedDisplay, error: EkranError)] = []
        var gone: [DisconnectedDisplay] = []

        if entries.count > 1, (try? setEnabled(true, displays: entries.map(\.id))) != nil {
            reconnected = entries
        } else {
            for entry in entries {
                do {
                    try setEnabled(true, displays: [entry.id])
                    reconnected.append(entry)
                } catch let failure as DisplayConfigurationError where Self.meansDisplayIsGone(failure.code) {
                    gone.append(entry)
                    failures.append((entry, EkranError("\(entry.name) is no longer connected (\(Format.cgError(failure.code))).")))
                } catch {
                    failures.append((entry, describeFailure(error, "Could not reconnect \(entry.name)")))
                }
            }
        }

        let removedIDs = Set((reconnected + gone).map(\.id))
        if !removedIDs.isEmpty {
            disconnectedStore.write { $0.removeAll { removedIDs.contains($0.id) } }
            persistDisconnected()
        }
        for entry in reconnected { Log.info(Self.category, "Reconnected \(entry.name) [\(entry.id)]") }
        for entry in gone { Log.warning(Self.category, "Forgetting disconnected display \(entry.name) [\(entry.id)]: it no longer exists") }
        for failure in failures where !gone.contains(failure.entry) {
            Log.error(Self.category, failure.error.message)
        }
        if refreshAfter, !reconnected.isEmpty { refreshAfterChange("reconnect") }
        return failures
    }

    private func setEnabled(_ enabled: Bool, displays: [DisplayID]) throws {
        try performConfiguration(.forSession) { config in
            for id in displays {
                try check(EKConfigureDisplayEnabled(config, id, enabled), enabled ? "enable display \(id)" : "disable display \(id)")
            }
        }
    }

    /// Error codes CGSConfigureDisplayEnabled returns for display IDs the window server doesn't know.
    private static func meansDisplayIsGone(_ code: CGError) -> Bool {
        code == .illegalArgument || code == .rangeCheck || code == .noneAvailable
    }

    // MARK: Persistence

    /// Saves the list (as written by a running session: not a clean quit) and publishes it.
    func persistDisconnected() {
        let list = disconnectedStore.snapshot
        disconnectedFile.saveNow(DisconnectedDisplaysFile(entries: list, cleanQuit: false))
        AppState.shared.mutate { $0.disconnectedDisplays = list }
    }

    /// stop(): records that this session ended normally. Displays still listed were left disconnected on purpose
    /// ("Reconnect disconnected displays when quitting" is off, or reconnecting failed).
    func markCleanQuit() {
        disconnectedFile.saveNow(DisconnectedDisplaysFile(entries: disconnectedStore.snapshot, cleanQuit: true))
    }

    /// start(): restores what the previous session left disconnected. After a crash (or when reconnecting on quit is
    /// on) every display is reconnected; otherwise it would stay dark until logout. After a normal quit with that
    /// option off the displays stay disconnected (reconcileDisconnected drops those the system re-enabled meanwhile,
    /// e.g. after a logout or restart).
    func restoreDisconnectedDisplays() {
        let stored = disconnectedFile.load()
        disconnectedStore.write { $0 = stored.entries }
        // Clear the clean-quit marker right away, so a crash of this session still triggers recovery next time.
        if stored.cleanQuit { persistDisconnected() }
        guard !stored.entries.isEmpty else { return }
        let names = stored.entries.map(\.name).joined(separator: ", ")
        if stored.cleanQuit, !SettingsStore.shared.settings.general.reconnectDisplaysOnQuit {
            Log.info(Self.category, "Keeping \(names) disconnected: Ekran quit normally and reconnecting on quit is off")
            return
        }
        Log.warning(Self.category, "\(stored.entries.count) display(s) were left disconnected by a previous session (\(names)); reconnecting them")
        let failures = reconnectEntries(stored.entries, refreshAfter: false)
        if let first = stillDisconnected(failures).first {
            AppState.shared.report(first.error, context: "Restore disconnected displays")
        }
    }

    /// Failures worth reporting: displays that still exist but could not be re-enabled (displays that are
    /// gone were forgotten silently).
    private func stillDisconnected(_ failures: [(entry: DisconnectedDisplay, error: EkranError)])
        -> [(entry: DisconnectedDisplay, error: EkranError)] {
        let remaining = Set(disconnectedStore.read { $0.map(\.id) })
        return failures.filter { remaining.contains($0.entry.id) }
    }

    /// Drops entries the system reconnected behind our back (replug / another app / re-enumeration): the display
    /// has an NSScreen again, or the same physical display is online and active under a new ID.
    func reconcileDisconnected(online: [DisplayID], screens: [DisplayID: NSScreen]) {
        let entries = disconnectedStore.snapshot
        guard !entries.isEmpty else { return }
        let now = Date()
        let entryIDs = Set(entries.map(\.id))
        var keysByID: [DisplayID: DisplayKey] = [:]
        var dropped: [DisconnectedDisplay] = []
        for entry in entries where now.timeIntervalSince(entry.disconnectedAt) > Self.reconcileGracePeriod {
            if screens[entry.id] != nil {
                dropped.append(entry)
                continue
            }
            for other in online where !entryIDs.contains(other) && CGDisplayIsActive(other) == 1 {
                let otherKey = keysByID[other] ?? DisplayKey.make(for: other)
                keysByID[other] = otherKey
                if otherKey == entry.key {
                    dropped.append(entry)
                    break
                }
            }
        }
        guard !dropped.isEmpty else { return }
        let ids = Set(dropped.map(\.id))
        disconnectedStore.write { $0.removeAll { ids.contains($0.id) } }
        persistDisconnected()
        Log.info(Self.category, "Displays reconnected outside Ekran: \(dropped.map(\.name).joined(separator: ", "))")
    }

    // MARK: Safety net

    /// End of every refresh (main thread), with the online displays it built (soft-disconnected ones are not in it).
    /// A soft-disconnected display stays dark for the whole login session unless Ekran enables it again, so when no
    /// built-in or external display is left online (the last wired monitor was unplugged; only Sidecar, AirPlay,
    /// virtual screens or displays switched off in software remain) the disconnected displays are reconnected, after
    /// a settle delay (deferred until the post-wake grace window expires) and a fresh re-check. Sleeping displays
    /// still count (AppState.hasWiredDisplay), and the check is paused while screens are asleep or while this login
    /// session is not on the console.
    func checkDisconnectSafetyNet(_ infos: [DisplayInfo]) {
        let net = disconnectSafetyNet
        let disconnectedIDs = Set(disconnectedStore.read { $0.map(\.id) })
        let noWiredDisplay = !disconnectedIDs.isEmpty
            && !AppState.shared.hasWiredDisplay(among: infos, excluding: disconnectedIDs)
        // A wired display returning or the disconnected set changing re-arms the safety net.
        if !noWiredDisplay {
            clearDisconnectSafetyNetFailures()
            if !net.sessionInactive {
                net.wakeGraceSince = nil
            }
        } else {
            if let failed = net.failedFor, failed != disconnectedIDs {
                net.failedFor = nil
            }
            if let retrying = net.retryFor, retrying != disconnectedIDs {
                net.retryAttempt = 0
                net.retryFor = nil
                cancelDisconnectSafetyNet()
            }
        }
        let needed = noWiredDisplay && isRunning && !isStopping && !net.screensAsleep && !net.sessionInactive
            && net.failedFor != disconnectedIDs
        if net.isRechecking {
            net.recheckVerdict = needed
            return
        }
        guard needed else {
            cancelDisconnectSafetyNet()
            return
        }
        // A back-off retry timer is already scheduled for this disconnected set: leave its cadence alone on
        // unrelated refreshes.
        if net.retryFor == disconnectedIDs, net.timer != nil {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let since = net.scheduledSince ?? now
        let deadline = max(since + Self.safetyNetMaximumWait, net.wakeGraceUntil)
        if net.timer != nil, now >= deadline {
            return
        }
        let earliestFire = max(now + Self.safetyNetDelay, net.wakeGraceUntil)
        let fireAt = min(earliestFire, deadline)
        if net.timer != nil, let currentFire = net.scheduledFireDate, fireAt <= currentFire {
            return
        }
        net.timer?.invalidate()
        if net.scheduledSince == nil {
            net.scheduledSince = since
            let wait = max(0, fireAt - now)
            Log.debug(Self.category, String(format: "No built-in or external display is online while displays are disconnected; checking again in %.1f s", wait))
        }
        net.scheduledFireDate = fireAt
        net.timer = MainRunLoop.schedule(after: max(0, fireAt - now), inModes: [.common]) { [weak self] in
            self?.runDisconnectSafetyNet()
        }
    }

    /// Whether this login session currently holds the console (Fast User Switching / LoginWindow). Fails open
    /// (returns true) when the session dictionary or key is missing so the safety net is never disabled blindly.
    static func isConsoleSessionActive() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any],
              let onConsole = info[kCGSessionOnConsoleKey as String] as? Bool else {
            return true
        }
        return onConsole
    }

    /// Extends the post-wake grace window so slow-waking monitors can re-enumerate before the safety net acts.
    /// Never shortens an existing grace window and never postpones past `wakeGraceMaximumWait` from the first wake
    /// of an ongoing sequence. Main thread only.
    func extendDisconnectSafetyNetWakeGrace(_ duration: TimeInterval) {
        let net = disconnectSafetyNet
        let now = ProcessInfo.processInfo.systemUptime
        let since: TimeInterval
        if let existing = net.wakeGraceSince, now < net.wakeGraceUntil || net.timer != nil {
            since = existing
        } else {
            since = now
            net.wakeGraceSince = now
        }
        let deadline = min(now + duration, since + Self.wakeGraceMaximumWait)
        if deadline > net.wakeGraceUntil {
            net.wakeGraceUntil = deadline
        }
    }

    /// Clears the failure latch and any back-off retry state and stops a pending timer so the next refresh evaluates
    /// fresh. Main thread only.
    func rearmDisconnectSafetyNet() {
        clearDisconnectSafetyNetFailures()
        cancelDisconnectSafetyNet()
    }

    /// Clears any failure latch and back-off retry state after a wake or session activation. Cancels a pending
    /// back-off retry timer, while preserving an active settle timer and its `scheduledSince` so repeated wakes
    /// past the wake-grace cap cannot reset the settle delay. Main thread only.
    func rearmDisconnectSafetyNetAfterWake() {
        let wasRetrying = disconnectSafetyNet.retryFor != nil
        clearDisconnectSafetyNetFailures()
        if wasRetrying { cancelDisconnectSafetyNet() }
    }

    /// Full reset on `start()`. Main thread only.
    func resetDisconnectSafetyNet() {
        disconnectSafetyNet.screensAsleep = false
        disconnectSafetyNet.sessionInactive = !Self.isConsoleSessionActive()
        disconnectSafetyNet.wakeGraceSince = nil
        disconnectSafetyNet.wakeGraceUntil = 0
        rearmDisconnectSafetyNet()
    }

    /// Clears failure-latch and retry-backoff tracking without touching timers. Main thread only.
    private func clearDisconnectSafetyNetFailures() {
        disconnectSafetyNet.failedFor = nil
        disconnectSafetyNet.retryAttempt = 0
        disconnectSafetyNet.retryFor = nil
    }

    /// Stops a scheduled re-check or retry timer (screens asleep, stop(), a wired display is back). Main thread only.
    func cancelDisconnectSafetyNet() {
        disconnectSafetyNet.timer?.invalidate()
        disconnectSafetyNet.timer = nil
        disconnectSafetyNet.scheduledSince = nil
        disconnectSafetyNet.scheduledFireDate = nil
    }

    /// The debounced re-check (or back-off retry): refreshes first, so the verdict is about the displays online now,
    /// then reconnects.
    private func runDisconnectSafetyNet() {
        let net = disconnectSafetyNet
        net.timer = nil
        let previousScheduledSince = net.scheduledSince
        net.scheduledSince = nil
        net.scheduledFireDate = nil
        guard isRunning, !isStopping, !net.screensAsleep, !net.sessionInactive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let remainingGrace = net.wakeGraceUntil - now
        if remainingGrace > 0 {
            net.scheduledSince = previousScheduledSince
            let fireAt = net.wakeGraceUntil
            net.scheduledFireDate = fireAt
            net.timer = MainRunLoop.schedule(after: remainingGrace, inModes: [.common]) { [weak self] in
                self?.runDisconnectSafetyNet()
            }
            return
        }
        guard !isRefreshing else {
            // A refresh further up the stack runs a nested run loop (the timer fires in the common modes); it would
            // ignore the re-check's refresh. Try again once it is over.
            net.scheduledSince = previousScheduledSince
            let fireAt = max(now + Self.safetyNetBusyDelay, net.wakeGraceUntil)
            net.scheduledFireDate = fireAt
            net.timer = MainRunLoop.schedule(after: max(0, fireAt - now), inModes: [.common]) { [weak self] in
                self?.runDisconnectSafetyNet()
            }
            return
        }
        net.isRechecking = true
        net.recheckVerdict = false
        performRefresh(reason: "disconnect safety net")
        net.isRechecking = false
        let entries = disconnectedStore.snapshot
        guard net.recheckVerdict, !entries.isEmpty else { return }

        let names = entries.map(\.name).joined(separator: ", ")
        let entryIDs = Set(entries.map(\.id))
        let isRetry = net.retryFor == entryIDs && net.retryAttempt > 0
        let totalAttempts = Self.safetyNetRetryDelays.count + 1
        if isRetry {
            Log.warning(Self.category, "No built-in or external display is left online; retrying reconnect of \(names) (attempt \(net.retryAttempt + 1) of \(totalAttempts))")
        } else {
            Log.warning(Self.category, "No built-in or external display is left online; reconnecting the disconnected displays (\(names))")
        }
        let failures = reconnectEntries(entries, refreshAfter: false)
        let failedIDs = Set(failures.map(\.entry.id))
        let reconnectedAny = entries.contains { !failedIDs.contains($0.id) }
        let remaining = Set(disconnectedStore.read { $0.map(\.id) })

        // Update retry / latch state before the refresh below so it neither overwrites a scheduled retry nor
        // re-triggers a latched failure.
        if remaining.isEmpty {
            clearDisconnectSafetyNetFailures()
        } else {
            if net.retryFor != remaining {
                net.retryAttempt = 0
                net.retryFor = remaining
            }
            let left = entries.filter { remaining.contains($0.id) }.map(\.name).joined(separator: ", ")
            if net.retryAttempt < Self.safetyNetRetryDelays.count {
                let delay = Self.safetyNetRetryDelays[net.retryAttempt]
                net.retryAttempt += 1
                net.failedFor = nil
                let retryNow = ProcessInfo.processInfo.systemUptime
                let fireAt = max(retryNow + delay, net.wakeGraceUntil)
                net.timer = MainRunLoop.schedule(after: max(0, fireAt - retryNow), inModes: [.common]) { [weak self] in
                    self?.runDisconnectSafetyNet()
                }
                Log.warning(Self.category, "The disconnect safety net could not reconnect \(left); retrying in \(Int(delay)) s (attempt \(net.retryAttempt) of \(totalAttempts) failed)")
            } else {
                net.failedFor = remaining
                net.retryAttempt = 0
                net.retryFor = nil
                Log.error(Self.category, "The disconnect safety net could not reconnect \(left) after \(totalAttempts) attempts; waiting for a wake, session or display change")
                if let first = stillDisconnected(failures).first {
                    AppState.shared.report(first.error, context: "Reconnect displays")
                }
            }
        }

        if reconnectedAny {
            AppState.shared.notify("Reconnected the disconnected displays because no other display was left.")
            refreshAfterChange("disconnect safety net")
        }
    }
}

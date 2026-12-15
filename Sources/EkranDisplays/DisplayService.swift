import AppKit
import Combine
import CoreGraphics
import EkranCore
import EkranPrivate

/// Everything display-topology related (see `DisplayServicing`): enumeration and change detection, modes
/// (including hidden ones, with the "Keep this resolution?" safety net for risky ones), arrangement, mirroring,
/// rotation, soft disconnect, HDR, reference presets, underscan, EDID and information rows, the identify overlay
/// and Sidecar.
///
/// Threading:
///  • Queries (`displays`, `display(id:)`, `display(key:)`, `modes(for:…)`, `currentMode(for:)`, `edid(for:)`…)
///    are safe from any thread (lock-protected caches).
///  • Enumeration and every MonitorPanel call run on the main thread; `refresh()` called elsewhere is
///    performed asynchronously on the main thread.
///  • Configuration changes are synchronous; call them from the main thread (UI / automation). They work from
///    other threads too, but hop to the main thread for MonitorPanel work.
public final class DisplayService: DisplayServicing {
    static let category = "displays"

    struct Lifecycle {
        var running = false
        var stopping = false
    }

    struct Topology {
        var displays: [DisplayInfo] = []
        var byID: [DisplayID: DisplayInfo] = [:]
        var byKey: [DisplayKey: DisplayInfo] = [:]

        init(displays: [DisplayInfo] = []) {
            self.displays = displays
            for info in displays {
                byID[info.id] = info
                if byKey[info.key] == nil { byKey[info.key] = info }
            }
        }
    }

    struct EDIDStore {
        var data: [DisplayKey: Data] = [:]
        /// Keys without an EDID (cleared on every refresh so they are retried).
        var misses: Set<DisplayKey> = []
    }

    // MARK: Thread-safe state

    let lifecycle = Protected(Lifecycle())
    let topology = Protected(Topology())
    let modeStore = Protected(ModeStore())
    let edidStore = Protected(EDIDStore())
    let extrasStore = Protected([DisplayID: DisplayExtras]())
    let disconnectedStore = Protected([DisconnectedDisplay]())
    let unconfirmedStore = Protected([DisplayKey: UnconfirmedModeRecord]())
    /// Mirror of GeneralSettings.hideUnsafeModes (SettingsStore must only be read on the main thread).
    let hideUnsafeModesSetting = Protected(true)

    // MARK: Main-thread state

    private(set) var isRefreshing = false
    private var willReconfigureSent = false
    private var callbackRegistered = false
    private var notificationTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    private let refreshDebouncer = Debouncer(delay: 0.35)
    private let wakeRefreshDebouncer = Debouncer(delay: 1.5)
    let sidecarDebouncer = Debouncer(delay: 0.3)
    let identifyOverlay = IdentifyOverlayController()
    /// Tentative (unconfirmed) risky mode changes and their "Keep this resolution?" panels. Main thread only.
    let pendingModes = PendingModeRegistry()
    /// Reconnects soft-disconnected displays when no wired display is left. Main thread only.
    let disconnectSafetyNet = DisconnectSafetyNet()
    /// The next-session check of kept risky modes. Main thread only.
    let keptModeChecks = KeptModeChecks()
    /// Recovery check for persisted unconfirmed risky modes. Main thread only.
    let unconfirmedChecks = UnconfirmedModeChecks()
    let disconnectedFile = JSONStore<DisconnectedDisplaysFile>(fileName: "disconnected.json",
                                                               defaultValue: DisconnectedDisplaysFile())
    let unconfirmedFile = JSONStore<UnconfirmedModesFile>(fileName: "unconfirmed-modes.json",
                                                          defaultValue: UnconfirmedModesFile())
    let backgroundQueue = DispatchQueue(label: "app.ekran.displays.background", qos: .utility)

    public init() {}

    var isRunning: Bool { lifecycle.read { $0.running } }
    var isStopping: Bool { lifecycle.read { $0.stopping } }

    // MARK: - Lifecycle

    public func start() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.start() }
            return
        }
        guard !isRunning else { return }
        lifecycle.write { $0 = Lifecycle(running: true, stopping: false) }
        Log.info(Self.category, "Starting (MonitorPanel \(EKMonitorPanelAvailable() ? "available" : "unavailable"), "
                 + "soft disconnect \(EKHasConfigureDisplayEnabled() ? "available" : "unavailable"))")
        resetDisconnectSafetyNet()
        observeSettings()
        registerReconfigurationCallback()
        registerNotifications()
        loadUnconfirmedModes()
        restoreDisconnectedDisplays()
        performRefresh(reason: "launch")
        refreshSidecarDevices()
        // Unconfirmed risky modes from a previous crash/quit are recovered first, then kept modes from an earlier
        // login session are checked: from the run loop in common modes, once every service has started.
        MainRunLoop.perform(inModes: [.common]) { [weak self] in self?.armStartupModeChecks() }
    }

    public func stop() {
        let work = { [self] in
            guard isRunning else { return }
            lifecycle.write { $0.stopping = true }
            cancelDisconnectSafetyNet()
            keptModeChecks.armed = false
            stopUnconfirmedModeChecks()
            // Displays come back first: one may return in its unconfirmed (session-only) mode, and its return watch
            // must still exist then.
            if SettingsStore.shared.settings.general.reconnectDisplaysOnQuit, !disconnectedStore.read({ $0.isEmpty }) {
                Log.info(Self.category, "Reconnecting soft-disconnected displays before quitting")
                reconnectAll()
            }
            // Unconfirmed risky modes never outlive the app: watched displays that are back in their unconfirmed mode
            // and every pending change get their previous mode back, synchronously.
            revertAllPendingModes()
            // A normal quit: displays still listed were left disconnected on purpose (not by a crash).
            markCleanQuit()
            unregisterReconfigurationCallback()
            unregisterNotifications()
            cancellables.removeAll()
            refreshDebouncer.cancel()
            wakeRefreshDebouncer.cancel()
            sidecarDebouncer.cancel()
            identifyOverlay.dismissAll(animated: false)
            lifecycle.write { $0 = Lifecycle(running: false, stopping: false) }
            Log.info(Self.category, "Stopped")
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
    }

    private func observeSettings() {
        hideUnsafeModesSetting.write { $0 = SettingsStore.shared.settings.general.hideUnsafeModes }
        SettingsStore.shared.$settings
            .map(\.general.hideUnsafeModes)
            .removeDuplicates()
            .sink { [weak self] value in self?.hideUnsafeModesSetting.write { $0 = value } }
            .store(in: &cancellables)
    }

    // MARK: - Queries

    public var displays: [DisplayInfo] { topology.read { $0.displays } }

    public func display(id: DisplayID) -> DisplayInfo? { topology.read { $0.byID[id] } }

    public func display(key: DisplayKey) -> DisplayInfo? { topology.read { $0.byKey[key] } }

    public var disconnectedDisplays: [DisconnectedDisplay] { disconnectedStore.snapshot }

    // MARK: - Refresh

    public func refresh() {
        performRefresh(reason: "requested")
    }

    /// Debounced refresh on the main thread (coalesces bursts of reconfiguration callbacks/notifications).
    func scheduleRefresh(reason: String) {
        refreshDebouncer.call { [weak self] in self?.performRefresh(reason: reason) }
    }

    /// Refresh after a configuration change made through this service (skipped while quitting).
    func refreshAfterChange(_ reason: String) {
        guard !isStopping else { return }
        performRefresh(reason: reason)
    }

    func performRefresh(reason: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.performRefresh(reason: reason) }
            return
        }
        // Re-entrant requests (an AppState observer or a displaysChanged subscriber calling refresh()) are dropped:
        // the state being published is current, and real configuration changes made from such a handler fire the
        // reconfiguration callback, which schedules a new refresh. (Re-running here could loop forever.)
        if isRefreshing {
            Log.debug(Self.category, "Ignoring re-entrant refresh (\(reason))")
            return
        }
        isRefreshing = true
        let started = DispatchTime.now().uptimeNanoseconds

        // MonitorPanel caches its display list; drop it so it re-enumerates. The manager built by the first lookup
        // after the reset is current, so the enumeration bracket keeps lookups of displays MonitorPanel does not list
        // from rebuilding it again (each rebuild costs tens of milliseconds of main-thread time). The bracket ends
        // before anything is published: handlers of displaysChanged may create displays and must find them.
        EKMPReset()
        let onlineSet: Set<DisplayID>
        var snapshots: [Snapshot] = []
        do {
            EKMPBeginEnumeration()
            defer { EKMPEndEnumeration() }
            let online = Self.onlineDisplayIDs()
            onlineSet = Set(online)
            let screens = Self.screensByID()
            reconcileDisconnected(online: online, screens: screens)
            let disconnectedIDs = Set(disconnectedStore.read { $0.map(\.id) })
            for id in online where !disconnectedIDs.contains(id) {
                if let snapshot = collectSnapshot(for: id, screen: screens[id], online: onlineSet) {
                    snapshots.append(snapshot)
                }
            }
        }

        // A display that left while the snapshots were taken answers with sentinel values: drop anything that is no
        // longer online and look again once the reconfiguration has settled.
        let stillOnline = Set(Self.onlineDisplayIDs())
        snapshots.removeAll { !stillOnline.contains($0.info.id) }
        if stillOnline != onlineSet {
            Log.debug(Self.category, "The online displays changed while refreshing (\(reason)); refreshing again")
            scheduleRefresh(reason: "displays changed during refresh")
        }

        var infos: [DisplayInfo] = []
        var extras: [DisplayID: DisplayExtras] = [:]
        var store = ModeStore()
        for snapshot in snapshots {
            let id = snapshot.info.id
            infos.append(snapshot.info)
            extras[id] = snapshot.extras
            store.sets[id] = snapshot.modeSet
            if let modes = snapshot.monitorPanelModes { store.monitorPanelModes[id] = modes }
            if !snapshot.knownToMonitorPanel { store.unknownToMonitorPanel.insert(id) }
        }
        infos.sort(by: Self.displayOrder)

        let previous = topology.read { $0.displays }
        topology.write { $0 = Topology(displays: infos) }
        extrasStore.write { $0 = extras }
        modeStore.write { $0 = store }
        edidStore.write { $0.misses.removeAll() }

        let previousKeys = Set(previous.map(\.key))
        let currentKeys = Set(infos.map(\.key))
        let added = infos.filter { !previousKeys.contains($0.key) }
        let removed = previous.filter { !currentKeys.contains($0.key) }
        let disconnected = disconnectedStore.snapshot
        AppState.shared.mutate { state in
            state.displays = infos
            state.disconnectedDisplays = disconnected
        }
        willReconfigureSent = false

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        if !added.isEmpty || !removed.isEmpty {
            Log.info(Self.category, "Displays changed (\(reason)): +\(added.map(\.name)) −\(removed.map(\.name)); now \(infos.count) online")
            // A Sidecar display coming or going changes the devices' connection state too (cheap to re-read).
            if isRunning { scheduleSidecarRefresh() }
        }
        Log.debug(Self.category, String(format: "Refresh (%@): %d display(s), %d disconnected, %.1f ms", reason, infos.count,
                                        disconnected.count, elapsed))

        prefetchEDIDs(infos: infos, extras: extras)
        reconcilePendingModes(with: infos)
        checkDisconnectSafetyNet(infos)
        forgetKeptModesChangedElsewhere(before: previous, after: infos)
        scheduleStartupModeChecks(for: infos, removed: removed)
        AppEvents.shared.displaysChanged.send(DisplayChange(added: added, removed: removed, current: infos))
        isRefreshing = false
    }

    struct Snapshot {
        var info: DisplayInfo
        var extras: DisplayExtras
        var modeSet: ModeSet
        var monitorPanelModes: MonitorPanelModes?
        var knownToMonitorPanel: Bool
    }

    /// Collects everything about one online display; nil when the display is no longer online (every CoreGraphics
    /// query about a vanished display returns sentinel values). Main thread only (MonitorPanel, NSScreen).
    func collectSnapshot(for id: DisplayID, screen: NSScreen?, online: Set<DisplayID>) -> Snapshot? {
        guard CGDisplayIsOnline(id) == 1 else {
            Log.debug(Self.category, "Display \(id) is not online anymore; skipping it")
            return nil
        }
        let coreDisplay = Self.coreDisplayInfo(id)
        let panelProperties = EKMPCopyDisplayProperties(id)
        let known = panelProperties != nil
        let framebuffer = Value.string(coreDisplay["IODisplayLocation"]).flatMap(FramebufferInfo.read(path:))

        let publicModes = ModeSet.publicModes(id)
        let fingerprint = ModeSet.fingerprint(publicModes)
        let records = known ? MPModeRecord.parse(EKMPCopyAllModes(id)) : nil
        let modeSet = ModeSet.build(displayID: id, publicModes: publicModes, fingerprint: fingerprint,
                                    monitorPanel: records, isFinal: true)
        let currentMode = CGDisplayCopyDisplayMode(id).map { modeSet.mode(for: $0) }

        let info = DisplayInfoBuilder.build(.init(
            id: id,
            coreDisplay: coreDisplay,
            monitorPanel: panelProperties ?? [:],
            framebuffer: framebuffer,
            screen: screen,
            currentMode: currentMode,
            isOwnVirtual: isOwnVirtual(id),
            online: online,
            isNotchedPanel: modeSet.isNotchedPanel
        ))
        let extras = DisplayExtras(coreDisplay: coreDisplay, monitorPanel: panelProperties ?? [:], framebuffer: framebuffer,
                                   bitsPerSample: screen.map { $0.depth.bitsPerSample })
        return Snapshot(info: info, extras: extras, modeSet: modeSet,
                        monitorPanelModes: records.map { MonitorPanelModes(fingerprint: fingerprint, records: $0) },
                        knownToMonitorPanel: known || !EKMonitorPanelAvailable())
    }

    /// Main first, then built-in, then left to right (top to bottom), then by ID.
    static func displayOrder(_ a: DisplayInfo, _ b: DisplayInfo) -> Bool {
        if a.isMain != b.isMain { return a.isMain }
        if a.isBuiltIn != b.isBuiltIn { return a.isBuiltIn }
        if a.bounds.minX != b.bounds.minX { return a.bounds.minX < b.bounds.minX }
        if a.bounds.minY != b.bounds.minY { return a.bounds.minY < b.bounds.minY }
        return a.id < b.id
    }

    // MARK: - Change detection

    private func registerReconfigurationCallback() {
        guard !callbackRegistered else { return }
        let result = CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        if result == .success {
            callbackRegistered = true
        } else {
            Log.error(Self.category, "Could not register the display reconfiguration callback: \(Format.cgError(result))")
        }
    }

    private func unregisterReconfigurationCallback() {
        guard callbackRegistered else { return }
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        callbackRegistered = false
    }

    fileprivate func handleReconfiguration(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        guard isRunning, !isStopping else { return }
        if flags.contains(.beginConfigurationFlag) {
            if !willReconfigureSent {
                willReconfigureSent = true
                AppEvents.shared.displaysWillReconfigure.send(())
            }
            return
        }
        Log.debug(Self.category, "Display \(display) reconfigured: \(Self.describe(flags))")
        modeStore.write { $0.sets[display] = nil }
        scheduleRefresh(reason: "reconfiguration")
    }

    private func registerNotifications() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            self?.scheduleRefresh(reason: "screen parameters changed")
        })
        // SidecarCore posts these in-process; observe the distributed center as well in case they arrive from
        // the Sidecar relay agent instead.
        let distributed = DistributedNotificationCenter.default()
        for name in Self.sidecarNotificationNames {
            notificationTokens.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.scheduleSidecarRefresh()
            })
            distributedTokens.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.scheduleSidecarRefresh()
            })
        }

        let workspace = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping else { return }
            Log.info(Self.category, "System woke from sleep")
            // If every display was disabled while asleep, macOS may not post screensDidWake on wake. Clear
            // screensAsleep here, re-arm any earlier failure latch, and defer the safety net through the post-wake
            // grace window so slow-waking monitors can re-enumerate first. Skip wake grace / re-arming while this
            // session is off-console so background wakes cannot advance this session's grace window.
            self.disconnectSafetyNet.screensAsleep = false
            if !self.disconnectSafetyNet.sessionInactive {
                self.extendDisconnectSafetyNetWakeGrace(Self.wakeGraceAfterSystemWake)
                self.rearmDisconnectSafetyNetAfterWake()
            }
            AppEvents.shared.systemDidWake.send(())
            self.wakeRefreshDebouncer.call { [weak self] in self?.performRefresh(reason: "wake") }
        })
        // Sleeping displays may drop off the online list: the disconnect safety net pauses while they sleep and
        // defers for a grace window after they wake.
        workspaceTokens.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping else { return }
            self.disconnectSafetyNet.screensAsleep = true
            self.cancelDisconnectSafetyNet()
        })
        workspaceTokens.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping else { return }
            self.disconnectSafetyNet.screensAsleep = false
            if !self.disconnectSafetyNet.sessionInactive {
                self.extendDisconnectSafetyNetWakeGrace(Self.wakeGraceAfterScreenWake)
                self.rearmDisconnectSafetyNetAfterWake()
            }
            AppEvents.shared.screensDidWake.send(())
            self.scheduleRefresh(reason: "screens woke")
        })
        // Pause the safety net while this login session is not on the console (Fast User Switching / LoginWindow),
        // and grant a post-wake grace window when it returns so monitors re-training their link can settle first.
        workspaceTokens.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping else { return }
            self.disconnectSafetyNet.sessionInactive = true
            self.cancelDisconnectSafetyNet()
        })
        workspaceTokens.append(workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            guard let self, self.isRunning, !self.isStopping else { return }
            self.disconnectSafetyNet.sessionInactive = false
            self.disconnectSafetyNet.screensAsleep = false
            self.extendDisconnectSafetyNetWakeGrace(Self.wakeGraceAfterScreenWake)
            self.rearmDisconnectSafetyNetAfterWake()
            self.scheduleRefresh(reason: "session active")
        })
    }

    private func unregisterNotifications() {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
        distributedTokens.forEach(DistributedNotificationCenter.default().removeObserver)
        distributedTokens.removeAll()
        workspaceTokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceTokens.removeAll()
    }

    static func describe(_ flags: CGDisplayChangeSummaryFlags) -> String {
        let names: [(CGDisplayChangeSummaryFlags, String)] = [
            (.movedFlag, "moved"), (.setMainFlag, "set main"), (.setModeFlag, "set mode"), (.addFlag, "added"),
            (.removeFlag, "removed"), (.enabledFlag, "enabled"), (.disabledFlag, "disabled"), (.mirrorFlag, "mirrored"),
            (.unMirrorFlag, "unmirrored"), (.desktopShapeChangedFlag, "desktop shape changed"),
        ]
        let parts = names.filter { flags.contains($0.0) }.map(\.1)
        return parts.isEmpty ? String(format: "flags 0x%X", flags.rawValue) : parts.joined(separator: ", ")
    }

    // MARK: - Helpers

    static func onlineDisplayIDs() -> [DisplayID] {
        displayList { max, ids, count in CGGetOnlineDisplayList(max, ids, count) }
    }

    static func activeDisplayIDs() -> [DisplayID] {
        displayList { max, ids, count in CGGetActiveDisplayList(max, ids, count) }
    }

    private static func displayList(_ fetch: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>) -> CGError)
        -> [DisplayID] {
        var count: UInt32 = 0
        guard fetch(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [DisplayID](repeating: kCGNullDirectDisplay, count: Int(count) + 4)
        var actual: UInt32 = 0
        let result = ids.withUnsafeMutableBufferPointer { buffer in fetch(UInt32(buffer.count), buffer.baseAddress, &actual) }
        guard result == .success else { return [] }
        return Array(ids.prefix(Int(actual)))
    }

    static func isOnline(_ id: DisplayID) -> Bool { onlineDisplayIDs().contains(id) }

    /// NSScreen per display ID (main thread).
    static func screensByID() -> [DisplayID: NSScreen] {
        var result: [DisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let id = screen.displayID, result[id] == nil { result[id] = screen }
        }
        return result
    }

    static func coreDisplayInfo(_ id: DisplayID) -> [String: Any] {
        guard let info = EKCoreDisplayCopyInfoDictionary(id) else { return [:] }
        return (info as NSDictionary) as? [String: Any] ?? [:]
    }

    /// A virtual screen created by Ekran (also matches by our vendor ID, e.g. helpers of a HiDPI mirror).
    func isOwnVirtual(_ id: DisplayID) -> Bool {
        if CGDisplayVendorNumber(id) == EkranApp.virtualVendorID { return true }
        return Services.virtualScreens?.isOwnVirtualDisplay(id) ?? false
    }

    /// Alias (main thread) or system name for messages.
    func displayLabel(_ id: DisplayID) -> String {
        guard let info = display(id: id) else { return "Display \(id)" }
        return Thread.isMainThread ? AppState.shared.displayName(info) : info.name
    }

    /// The display's stable key. Nil for an ID that is not online: unknown IDs have no UUID and report sentinel
    /// vendor/model/serial values, which would yield a bogus fallback key shared by every vanished display.
    func key(for id: DisplayID) -> DisplayKey? {
        if let info = display(id: id) { return info.key }
        return CGDisplayIsOnline(id) == 1 ? DisplayKey.make(for: id) : nil
    }

    /// Persists a protection target (optional) and fires AppEvents.userChangedConfiguration on the main thread.
    func didChangeConfiguration(_ id: DisplayID, kind: ConfigurationChangeKind,
                                persist: ((inout DisplaySettings) -> Void)? = nil) {
        let key = key(for: id)
        MainThread.run {
            if let persist, let key { SettingsStore.shared.updateDisplay(key, persist) }
            AppEvents.shared.userChangedConfiguration.send(ConfigurationChange(id: id, kind: kind))
        }
    }
}

/// CGDisplayRegisterReconfigurationCallback trampoline (userInfo = unretained DisplayService).
private func displayReconfigurationCallback(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags,
                                            _ userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    let service = Unmanaged<DisplayService>.fromOpaque(userInfo).takeUnretainedValue()
    MainThread.run { service.handleReconfiguration(display: display, flags: flags) }
}

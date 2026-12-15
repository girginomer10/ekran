import Foundation
import AppKit
import Combine
import CoreGraphics
import EkranCore
import EkranPrivate

/// Coordinates native brightness (DisplayServices), DDC/CI hardware, software dimming and the XDR boost into ONE
/// brightness model per display and publishes it in `AppState.controls`.
///
/// Model: every display has a single *combined* brightness 0...1. Depending on the backend it is split into a
/// hardware part (native backlight or DDC) and a software part (gamma table / overlay through ColorServicing),
/// see `BrightnessCurve`. The unified level adds the XDR boost range on top (1...2).
///
/// Threading: all mutable state lives on the main thread. Public setters may be called from any thread and hop
/// to the main thread; getters read a lock-protected snapshot of the published state. Hardware I/O runs on
/// background queues (DisplayServices in `NativeBrightnessIO`, DDC inside DDCServicing).
public final class BrightnessService: BrightnessServicing {
    static let category = "brightness"

    // MARK: Main-thread state (used by the extensions in this module)

    var entries: [DisplayID: DisplayEntry] = [:]
    var started = false
    /// When start() ran; bounds the wait for DDC's first channel scan.
    var startedAt = Date.distantPast
    var cancellables = Set<AnyCancellable>()
    /// Settings as last seen by `handleSettingsChanged`, to diff what changed.
    var lastSettings = AppSettings()
    let animator = BrightnessAnimator()
    let nativeIO = NativeBrightnessIO()
    var pollTimer: Timer?
    /// Ticks of `pollTimer`; most native displays are read only every `nativeSlowTicks` ticks.
    var pollTickCount = 0
    var ddcPollTimer: Timer?
    var ddcPollTimerInterval: TimeInterval = 0
    /// Last built-in level reported through AppEvents.builtInBrightnessChanged (nil = not observed yet).
    var lastBuiltInLevel: Double?
    /// Brightness sync: the source the targets follow and the level last passed on.
    var syncState = SyncState()
    var lastErrorReports: [String: Date] = [:]
    let refreshAllDebouncer = Debouncer(delay: 0.25)
    let wakeDebouncer = Debouncer(delay: 2.5)
    let screenParametersDebouncer = Debouncer(delay: 0.4)

    // MARK: Snapshot for thread-safe reads

    private let snapshotLock = NSLock()
    private var snapshotStates: [DisplayID: DisplayControlState] = [:]
    /// HiDPI helper virtual display → the physical display it serves.
    private var snapshotHelpers: [DisplayID: DisplayID] = [:]

    public init() {}

    // MARK: - EkranService

    public func start() {
        MainThread.run { self.startOnMain() }
    }

    public func stop() {
        MainThread.sync { self.stopOnMain() }
    }

    // MARK: - BrightnessServicing: detection

    public func refresh(_ id: DisplayID) {
        onMain { $0.refreshDisplay(id, reason: .manual) }
    }

    public func refreshAll() {
        onMain { $0.scheduleRefreshAll() }
    }

    public func backend(for id: DisplayID) -> BrightnessBackend {
        snapshot(for: id)?.backend ?? .none
    }

    /// A display still waiting for DDC discovery reports backend `.none` but accepts requests (isPending). A display
    /// with nothing published yet (it appeared a moment ago and its first refresh is still running) is looked at
    /// right away when asked on the main thread, as the request that follows would do (ensureEntry).
    public func canControlBrightness(for id: DisplayID) -> Bool {
        if let state = snapshot(for: id) { return state.canControlBrightness }
        guard Thread.isMainThread else { return false }
        return ensureEntry(resolveTarget(id))?.acceptsBrightness ?? false
    }

    public func rereadNativeLevel(for id: DisplayID) {
        onMain { $0.rereadNative(id) }
    }

    // MARK: - BrightnessServicing: brightness

    public func level(for id: DisplayID) -> Double {
        snapshot(for: id)?.unifiedLevel ?? 1
    }

    public func setLevel(_ level: Double, for id: DisplayID, animated: Bool) {
        onMain { $0.applyLevel(level, to: id, animated: animated, origin: .user) }
    }

    public func brightness(for id: DisplayID) -> Double {
        snapshot(for: id)?.brightness ?? 1
    }

    public func setBrightness(_ value: Double, for id: DisplayID, animated: Bool) {
        onMain { $0.applyBrightness(value, to: id, animated: animated, origin: .user) }
    }

    @discardableResult
    public func step(_ direction: Int, fine: Bool, for id: DisplayID) -> Double {
        MainThread.sync { self.performStep(direction, fine: fine, id: id) }
    }

    public func setXDRBoost(_ factor: Double, for id: DisplayID) {
        onMain { $0.applyXDRBoost(factor, to: id) }
    }

    // MARK: - BrightnessServicing: DDC extras

    public func setContrast(_ value: Double, for id: DisplayID) {
        onMain { $0.performSetContrast(value, id: id) }
    }

    public func setVolume(_ value: Double, for id: DisplayID) {
        onMain { $0.performSetVolume(value, id: id) }
    }

    public func setMuted(_ muted: Bool, for id: DisplayID) {
        onMain { $0.performSetMuted(muted, id: id) }
    }

    @discardableResult
    public func stepVolume(_ direction: Int, fine: Bool, for id: DisplayID) -> Double? {
        MainThread.sync { self.performStepVolume(direction, fine: fine, id: id) }
    }

    public func setInputSource(_ value: UInt16, for id: DisplayID) {
        onMain { $0.performSetInputSource(value, id: id) }
    }

    public func setPowerMode(_ mode: DDCPowerMode, for id: DisplayID) {
        onMain { $0.performSetPowerMode(mode, id: id) }
    }

    // MARK: - Lifecycle

    private func startOnMain() {
        guard !started else { return }
        started = true
        startedAt = Date()
        lastSettings = SettingsStore.shared.settings
        animator.onFrame = { [weak self] id, value, finished in
            self?.animationFrame(id: id, value: value, finished: finished)
        }
        subscribe()
        refreshAllNow(reason: .launch)
        Log.info(Self.category, "Started; tracking \(entries.count) display(s)")
    }

    private func subscribe() {
        let events = AppEvents.shared
        events.displaysChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in self?.handleDisplaysChanged(change) }
            .store(in: &cancellables)
        events.systemDidWake.merge(with: events.screensDidWake)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleWake() }
            .store(in: &cancellables)
        // didChange fires after the new value is stored (unlike $settings, which emits in willSet), so everything
        // the handler calls that reads SettingsStore.shared.settings already sees it.
        SettingsStore.shared.didChange
            .sink { [weak self] settings in self?.onMain { $0.handleSettingsChanged(settings) } }
            .store(in: &cancellables)
        AppState.shared.$hiDPIMirrors
            .sink { [weak self] mirrors in self?.updateHelperMap(mirrors) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.screenParametersChanged() }
            .store(in: &cancellables)
    }

    private func stopOnMain() {
        guard started else { return }
        cancellables.removeAll()
        refreshAllDebouncer.cancel()
        wakeDebouncer.cancel()
        screenParametersDebouncer.cancel()
        pollTimer?.invalidate()
        pollTimer = nil
        ddcPollTimer?.invalidate()
        ddcPollTimer = nil
        // Land running transitions on their targets so no display is left mid-fade.
        for id in animator.animatingIDs {
            if let entry = entries[id] { applyOutputs(entry, entry.target) }
        }
        animator.cancelAll()
        for entry in entries.values {
            // Throttled DDC writes may still be pending: send the final value now.
            if entry.backend == .ddc { flushDDCBrightness(entry.id) }
            entry.ddcRecheck?.cancel()
            entry.ddcRecheck = nil
            entry.discoveryCheck?.cancel()
            entry.discoveryCheck = nil
            entry.discoveryCheckDeadline = nil
            entry.saveDebouncer.cancel()
            flushSave(entry)
        }
        nativeIO.waitUntilIdle()
        started = false
        Log.info(Self.category, "Stopped")
    }

    // MARK: - Publishing

    /// Publishes the entry's state into AppState.controls (main thread) and the thread-safe snapshot.
    func publish(_ entry: DisplayEntry) {
        guard entries[entry.id] === entry else { return }
        let state = makeState(entry)
        guard entry.publishedState != state else { return }
        entry.publishedState = state
        storeSnapshot(state, for: entry.id)
        let id = entry.id
        AppState.shared.mutate { $0.controls[id] = state }
    }

    func makeState(_ entry: DisplayEntry) -> DisplayControlState {
        let preference = displaySettings(entry).brightnessBackend
        let parts = curve.split(entry.target, backend: entry.backend)
        let hardware: Double? = entry.usesHardware && entry.hardwareKnown ? parts.hardware : nil
        // With an unknown hardware level (or no backend chosen yet) nothing has been applied: report what is
        // really on screen.
        let unapplied = (entry.usesHardware && !entry.hardwareKnown) || entry.awaitingDDC
        let software = unapplied ? entry.lastSoftwareSent : parts.software
        let ddc = supportsDDC(entry, preference: preference)
        return DisplayControlState(
            backend: entry.backend,
            // Unmanaged: full brightness. Pending DDC discovery: the level requested meanwhile, else the last known
            // (saved) one.
            brightness: entry.backend == .none && !entry.awaitingDDC ? 1 : entry.target,
            xdrBoost: entry.xdrBoost,
            maxXDRBoost: entry.maxXDRBoost,
            hardwareBrightness: hardware,
            softwareBrightness: software,
            contrast: ddc ? entry.contrast : nil,
            volume: ddc ? entry.volume : nil,
            isMuted: ddc ? entry.isMuted : nil,
            supportsDDC: ddc,
            ddcReadable: ddc && entry.ddcReadable,
            inputSource: ddc ? entry.inputSource : nil,
            ddcMaxBrightness: ddc ? entry.ddcBrightnessMax : nil,
            lastError: entry.lastError ?? statusNote(entry, preference: preference),
            isPending: entry.awaitingDDC || entry.pendingUserLevel != nil
                || (entry.usesHardware && !entry.hardwareKnown && !entry.levelEstablished),
            pendingBrightness: entry.pendingUserLevel
        )
    }

    /// Shown (as lastError) while automatic detection uses software dimming because the monitor answers no DDC reads.
    static let noDDCReadsNote = "No DDC reads — using software dimming; choose Hardware if your monitor is write-only"

    /// A lasting explanation of how brightness is controlled, when it needs one.
    func statusNote(_ entry: DisplayEntry, preference: BrightnessBackendPreference) -> String? {
        guard entry.ddcAvailable, entry.ddcSilent, entry.backend == .software,
              preference == .automatic || preference == .native else { return nil }
        return Self.noDDCReadsNote
    }

    /// DDC/CI is usable for contrast, volume, input and power: a channel is matched and automatic detection has not
    /// given up on it. Forcing Hardware keeps DDC for write-only monitors.
    func supportsDDC(_ entry: DisplayEntry, preference: BrightnessBackendPreference) -> Bool {
        entry.ddcAvailable && (!entry.ddcSilent || preference == .hardware)
    }

    // MARK: - Snapshot & target resolution

    func snapshot(for id: DisplayID) -> DisplayControlState? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshotStates[snapshotHelpers[id] ?? id]
    }

    func storeSnapshot(_ state: DisplayControlState?, for id: DisplayID) {
        snapshotLock.lock()
        snapshotStates[id] = state
        snapshotLock.unlock()
    }

    private func updateHelperMap(_ mirrors: [DisplayID: DisplayID]) {
        var map: [DisplayID: DisplayID] = [:]
        for (physical, helper) in mirrors { map[helper] = physical }
        snapshotLock.lock()
        snapshotHelpers = map
        snapshotLock.unlock()
    }

    /// While HiDPI mirroring is active the visible screen (e.g. "display under the mouse") is the helper virtual
    /// display; brightness requests for it are redirected to the physical display behind it.
    func resolveTarget(_ id: DisplayID) -> DisplayID {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshotHelpers[id] ?? id
    }

    // MARK: - Helpers

    /// Runs `block` on the main thread (immediately when already there).
    func onMain(_ block: @escaping (BrightnessService) -> Void) {
        if Thread.isMainThread {
            block(self)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                block(self)
            }
        }
    }

    var curve: BrightnessCurve {
        BrightnessCurve(SettingsStore.shared.settings.brightness)
    }

    func displaySettings(_ entry: DisplayEntry) -> DisplaySettings {
        SettingsStore.shared.displaySettings(for: entry.key)
    }

    func displayName(_ entry: DisplayEntry) -> String {
        AppState.shared.displayName(entry.id)
    }

    func savedBrightness(_ entry: DisplayEntry) -> Double? {
        displaySettings(entry).savedBrightness.map { $0.clamped(to: 0...1) }
    }

    func ddcRange(_ entry: DisplayEntry) -> DDCRange {
        DDCRange(settings: displaySettings(entry), reportedMax: entry.ddcBrightnessMax)
    }

    /// The software dimming factor really applied (ColorServicing is the source of truth).
    func currentSoftware(_ entry: DisplayEntry) -> Double {
        if let value = Services.color?.softwareBrightness(for: entry.id) {
            entry.lastSoftwareSent = value.clamped(to: 0...1)
        }
        return entry.lastSoftwareSent
    }

    /// Sets the model value without touching outputs.
    func setModelTarget(_ entry: DisplayEntry, _ value: Double) {
        entry.target = value.clamped(to: 0...1)
        if !animator.isAnimating(entry.id) { entry.current = entry.target }
    }

    /// Makes the software part match the model (e.g. lifts dimming once the hardware is above its minimum).
    func reconcileSoftware(_ entry: DisplayEntry) {
        sendSoftware(entry, curve.split(entry.target, backend: entry.backend).software)
    }

    /// Shows an error toast at most every 30 s per key (avoids a toast per slider tick).
    func reportThrottled(_ error: Error, key: String, context: String) {
        let now = Date()
        if let last = lastErrorReports[key], now.timeIntervalSince(last) < 30 { return }
        lastErrorReports[key] = now
        AppState.shared.report(error, context: context)
    }
}

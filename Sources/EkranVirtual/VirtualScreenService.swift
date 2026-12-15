import Foundation
import AppKit
import Combine
import CoreGraphics
import EkranCore
import EkranPrivate

/// Virtual screens ("dummies") backed by CGVirtualDisplay, and HiDPI-by-mirroring for physical displays
/// (a helper virtual screen with 2x modes becomes the mirror master of the physical display).
///
/// Threading: every mutation runs on the main thread (public mutating methods hop there synchronously).
/// The connection tables are also guarded by `lock`, so the query methods (`isOwnVirtualDisplay`,
/// `displayID(for:)`, `config(forDisplay:)`, …) are safe from any thread — DisplayService calls
/// `isOwnVirtualDisplay` while it enumerates displays. Never call other services while holding `lock`.
public final class VirtualScreenService: VirtualScreenServicing {
    static let log = "virtual"

    // MARK: - Records

    /// A live CGVirtualDisplay. `handle` is the only strong reference: dropping it destroys the display.
    struct Connection {
        let configID: UUID
        var config: VirtualScreenConfig
        let handle: NSObject
        let displayID: DisplayID
        /// Identifies this particular display instance (stale callbacks compare against it).
        let token: UInt64
        var plan: VirtualDisplayPlan
    }

    enum HelperPhase { case pending, active }

    /// HiDPI mirroring state of one physical display.
    struct HelperRecord {
        let physicalID: DisplayID
        let physicalKey: DisplayKey
        let physicalName: String
        let helperConfigID: UUID
        let helperID: DisplayID
        /// Same token as the helper's Connection.
        let token: UInt64
        /// Started by the service (launch, reconnect, wake) rather than by the user.
        let automatic: Bool
        /// Native panel size in pixels (orientation-adjusted).
        let native: ResolutionSize
        let refreshRate: Double
        var phase: HelperPhase
        /// "Looks like" resolution in points.
        var target: ResolutionSize
        var physicalWasMain = false
        var physicalOrigin: CGPoint = .zero
        /// The panel's confirmed mode when mirroring began; finalizeMirroring gives it back if mirroring changed it.
        var physicalMode: DisplayMode?
        /// A risky resolution of the panel that was waiting for Keep / Revert when mirroring began (`physicalMode` is
        /// then the mode a revert returns to, not the unconfirmed one).
        var pendingChangeAtStart: PendingModeChange?
        /// Whether the helper (the mirror set) held the main display role at the last check.
        var helperIsMain = false
        var mirrorBrokenSince: Date?
        /// Re-mirroring attempts after wake (reset once the mirror is healthy again).
        var remirrorAttempts = 0
    }

    enum TeardownReason {
        /// User turned HiDPI off (or mirroring was changed elsewhere): un-mirror, release the helper.
        case userDisabled
        /// The asynchronous setup failed: un-mirror if needed, release the helper.
        case setupFailed
        /// The physical display went away: release the helper, keep the setting.
        case physicalLost
        /// macOS removed the helper: clean up, keep the setting.
        case helperLost
    }

    // MARK: - State guarded by `lock` (written on the main thread only)

    let lock = NSLock()
    /// Config ID → live display. Includes HiDPI helpers (keyed by their ephemeral config ID).
    var connections: [UUID: Connection] = [:]
    /// Physical display ID → HiDPI helper state.
    var helpers: [DisplayID: HelperRecord] = [:]

    // MARK: - Main-thread state

    var started = false
    var cancellables = Set<AnyCancellable>()
    var tokenCounter: UInt64 = 0
    var launchWork: [DispatchWorkItem] = []
    /// Screens disconnected for a rebuild that should come back (cleared by an explicit disconnect).
    var pendingReconnects: Set<UUID> = []
    /// Recent failures per display; automatic re-enabling pauses after repeated failures.
    var autoEnableFailures: [DisplayKey: [Date]] = [:]
    /// Physical displays whose helper is being rebuilt: automatic enabling waits until this monotonic uptime
    /// (`ProcessInfo.processInfo.systemUptime`) passes so the old helper (same identity) is gone first.
    var deferredAutoEnable: [DisplayID: TimeInterval] = [:]
    /// Last system / screen wake (mirror sets can be briefly rebuilt by macOS after waking).
    var lastWakeAt: Date?
    /// Pending mode changes (PendingModeChange.id) already logged as holding back automatic HiDPI.
    var loggedModeChangeHolds: Set<UUID> = []
    /// Display keys already logged as holding back automatic HiDPI for an active unconfirmed-mode record.
    var loggedUnconfirmedModeHolds: Set<DisplayKey> = []
    let screenReconcileDebouncer = Debouncer(delay: 0.6)
    let mirrorReconcileDebouncer = Debouncer(delay: 0.8)
    let refreshDebouncer = Debouncer(delay: 0.3)

    public init() {}

    // MARK: - VirtualScreenServicing: queries (any thread)

    public var isSupported: Bool { EKVirtualDisplaySupported() }

    public func isConnected(_ configID: UUID) -> Bool {
        withLock { connections[configID] != nil }
    }

    public func displayID(for configID: UUID) -> DisplayID? {
        withLock { connections[configID]?.displayID }
    }

    public func config(forDisplay id: DisplayID) -> VirtualScreenConfig? {
        withLock { connections.values.first { $0.displayID == id }?.config }
    }

    public func isOwnVirtualDisplay(_ id: DisplayID) -> Bool {
        guard id != kCGNullDirectDisplay else { return false }
        if withLock({ connections.values.contains { $0.displayID == id } }) { return true }
        // Also covers the short window between creating a display and registering it.
        return CGDisplayVendorNumber(id) == EkranApp.virtualVendorID
    }

    public func hiDPIMirrorHelper(for physical: DisplayID) -> DisplayID? {
        withLock { helpers[physical]?.helperID }
    }

    /// Exactly the point ladder `connect` builds for `config` (same function, same limits); pure, any thread.
    public func plannedResolutions(for config: VirtualScreenConfig) -> [ResolutionSize] {
        VirtualDisplayPlan.pointLadder(for: config).resolutions
    }

    // MARK: - VirtualScreenServicing: commands (hop to the main thread)

    public func start() {
        MainThread.sync { self.startOnMain() }
    }

    public func stop() {
        MainThread.sync { self.stopOnMain() }
    }

    @discardableResult
    public func add(_ config: VirtualScreenConfig) -> VirtualScreenConfig {
        MainThread.sync { self.addOnMain(config) }
    }

    public func update(_ config: VirtualScreenConfig) {
        MainThread.sync { self.updateOnMain(config) }
    }

    public func remove(_ configID: UUID) {
        MainThread.sync { self.removeOnMain(configID) }
    }

    @discardableResult
    public func connect(_ configID: UUID) throws -> DisplayID {
        try MainThread.sync { Result { try self.connectOnMain(configID) } }.get()
    }

    public func disconnect(_ configID: UUID) {
        MainThread.sync { self.disconnectOnMain(configID, userInitiated: true) }
    }

    public func toggle(_ configID: UUID) {
        MainThread.sync { self.toggleOnMain(configID) }
    }

    public func enableHiDPIMirror(for physical: DisplayID, config: HiDPIMirrorConfig?) throws {
        try MainThread.sync { Result { try self.enableHiDPIMirrorOnMain(physical, request: config, automatic: false) } }.get()
    }

    public func disableHiDPIMirror(for physical: DisplayID) {
        MainThread.sync { self.disableHiDPIMirrorOnMain(physical) }
    }

    // MARK: - Lifecycle

    func startOnMain() {
        guard !started else { return }
        guard isSupported else {
            Log.info(Self.log, "CGVirtualDisplay is not available on this system; virtual screens and HiDPI mirroring are disabled")
            return
        }
        started = true
        sanitizeStoredConfigs()
        observeChanges()
        scheduleLaunchWork()
        Log.info(Self.log, "Started (\(SettingsStore.shared.settings.virtualScreens.count) configured virtual screen(s))")
    }

    func stopOnMain() {
        let wasStarted = started
        started = false
        cancellables.removeAll()
        launchWork.forEach { $0.cancel() }
        launchWork.removeAll()
        screenReconcileDebouncer.cancel()
        mirrorReconcileDebouncer.cancel()
        refreshDebouncer.cancel()
        pendingReconnects.removeAll()
        deferredAutoEnable.removeAll()
        loggedModeChangeHolds.removeAll()
        loggedUnconfirmedModeHolds.removeAll()

        // 1. Give the physical displays back first (un-mirror, main display role) so they return cleanly.
        //    HiDPI settings stay enabled: the mirrors are re-established on the next launch.
        let records = withLock { Array(helpers.values) }
        for record in records {
            detachPhysical(record)
        }

        // 2. Release every virtual display (outside the lock: deallocation talks to WindowServer).
        var released: [UUID: Connection] = [:]
        withLock {
            released = connections
            connections.removeAll()
            helpers.removeAll()
        }
        let count = released.count
        released.removeAll()

        AppState.shared.mutate { state in
            state.connectedVirtualScreens.removeAll()
            state.hiDPIMirrors.removeAll()
            state.pendingHiDPISetups.removeAll()
        }
        if wasStarted || count > 0 {
            Log.info(Self.log, "Stopped; released \(count) virtual display(s)")
        }
    }

    /// Repairs stored configs: drops helpers (never stored), fixes duplicate IDs and serial numbers.
    func sanitizeStoredConfigs() {
        let stored = SettingsStore.shared.settings.virtualScreens
        var seenIDs = Set<UUID>()
        var seenSerials = Set<UInt32>()
        var cleaned: [VirtualScreenConfig] = []
        var changes: [String] = []
        for var config in stored {
            if config.isHiDPIMirrorHelper {
                changes.append("dropped stored HiDPI helper “\(config.name)”")
                continue
            }
            if !seenIDs.insert(config.id).inserted {
                config.id = UUID()
                seenIDs.insert(config.id)
                changes.append("new ID for duplicate “\(config.name)”")
            }
            if config.serialNumber == 0 || seenSerials.contains(config.serialNumber) {
                config.serialNumber = Self.randomSerial(excluding: seenSerials)
                changes.append("new serial number for “\(config.name)”")
            }
            seenSerials.insert(config.serialNumber)
            cleaned.append(config)
        }
        guard !changes.isEmpty else { return }
        SettingsStore.shared.update { $0.virtualScreens = cleaned }
        Log.info(Self.log, "Repaired stored virtual screens: " + changes.joined(separator: "; "))
    }

    func observeChanges() {
        let store = SettingsStore.shared

        // Virtual screen configs edited anywhere (service API or Settings UI writing settings directly).
        store.$settings
            .map(\.virtualScreens)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleScreenReconcile() }
            .store(in: &cancellables)

        // HiDPI mirror preferences (toggled elsewhere, presets, imported settings).
        store.$settings
            .map { $0.displays.compactMapValues(\.hiDPIMirror) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleMirrorReconcile() }
            .store(in: &cancellables)

        // Displays appearing / disappearing / changing mode or mirroring.
        AppEvents.shared.displaysChanged
            .sink { [weak self] _ in self?.scheduleMirrorReconcile() }
            .store(in: &cancellables)

        // Displays soft-disconnected / reconnected through Ekran (also entries DisplayService drops because the
        // display came back on its own): release helpers of disconnected panels, bring HiDPI back after reconnect.
        AppState.shared.$disconnectedDisplays
            .map { Set($0.map(\.id)) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleMirrorReconcile() }
            .store(in: &cancellables)

        // A resolution waiting for Keep / Revert holds back automatic HiDPI for its display (reconcileHiDPIMirrors).
        // Deciding it (Keep, Revert, timeout) does not always change the display configuration, so the pass is run
        // again whenever the set of pending displays changes: HiDPI really comes back once the change is decided.
        AppState.shared.$pendingModeChanges
            .map { Set($0.keys) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleMirrorReconcile() }
            .store(in: &cancellables)

        // A persisted unconfirmed-mode recovery record also holds back automatic HiDPI until recovery clears it
        // (e.g. while a display is asleep at launch or waiting on a revert retry after pendingModeChanges cleared).
        AppState.shared.$unconfirmedModeKeys
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] keys in
                self?.loggedUnconfirmedModeHolds.formIntersection(keys)
                self?.scheduleMirrorReconcile()
            }
            .store(in: &cancellables)

        AppEvents.shared.systemDidWake
            .merge(with: AppEvents.shared.screensDidWake)
            .sink { [weak self] _ in
                guard let self else { return }
                self.lastWakeAt = Date()
                self.scheduleMirrorReconcile(after: 1.5)
            }
            .store(in: &cancellables)
    }

    /// Connects "connect on launch" screens (staggered) and then re-establishes HiDPI mirrors.
    func scheduleLaunchWork() {
        let launchConfigs = SettingsStore.shared.settings.virtualScreens.filter { $0.connectOnLaunch && !$0.isHiDPIMirrorHelper }
        for (index, config) in launchConfigs.enumerated() {
            let configID = config.id
            let name = config.name
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.started, !self.isConnected(configID) else { return }
                guard SettingsStore.shared.settings.virtualScreens.contains(where: { $0.id == configID }) else { return }
                do {
                    try self.connectOnMain(configID)
                } catch {
                    AppState.shared.report(error, context: "Could not connect virtual screen “\(name)”")
                }
            }
            launchWork.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(index), execute: item)
        }

        let mirrors = DispatchWorkItem { [weak self] in
            guard let self, self.started else { return }
            self.reconcileHiDPIMirrors()
        }
        launchWork.append(mirrors)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(launchConfigs.count) + 1.0, execute: mirrors)
    }

    // MARK: - Display creation (shared by virtual screens and HiDPI helpers)

    /// Creates a CGVirtualDisplay from `plan` and registers it under `config.id`. MAIN THREAD.
    func createDisplay(config: VirtualScreenConfig, plan: VirtualDisplayPlan) throws -> Connection {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isSupported else { throw EkranError("Virtual screens are not supported on this version of macOS.") }
        let specs = plan.modeSpecs()
        guard !specs.isEmpty else { throw EkranError("“\(plan.name)” has no valid resolution.") }

        let token = makeToken()
        let configID = config.id
        let terminationHandler: () -> Void = { [weak self] in
            self?.handleTermination(configID: configID, token: token)
        }
        guard let handle = EKVirtualDisplayCreate(plan.name, plan.vendorID, plan.productID, plan.serialNumber,
                                                  UInt32(plan.maxPixels.width), UInt32(plan.maxPixels.height),
                                                  plan.sizeInMillimeters, terminationHandler) else {
            throw EkranError("macOS refused to create the virtual screen “\(plan.name)”.")
        }

        var applied = Self.apply(specs, to: handle, hiDPI: plan.hiDPI)
        if !applied && plan.refreshRates != [60] {
            Log.warning(Self.log, "“\(plan.name)”: modes at \(Int(plan.refreshRate)) Hz were rejected; retrying at 60 Hz")
            applied = Self.apply(plan.modeSpecs(refreshRates: [60]), to: handle, hiDPI: plan.hiDPI)
        }
        // On failure `handle` goes out of scope here, which destroys the half-created display.
        guard applied else {
            throw EkranError("macOS rejected the resolutions of the virtual screen “\(plan.name)”.")
        }
        let displayID = EKVirtualDisplayGetID(handle)
        guard displayID != kCGNullDirectDisplay else {
            throw EkranError("macOS did not assign a display ID to the virtual screen “\(plan.name)”.")
        }

        let connection = Connection(configID: configID, config: config, handle: handle, displayID: displayID,
                                    token: token, plan: plan)
        withLock { connections[configID] = connection }
        Log.info(Self.log, "Created virtual display \(displayID) “\(plan.name)” (serial \(plan.serialNumber)): \(plan.summary)")
        return connection
    }

    static func apply(_ specs: [EKVirtualDisplayModeSpec], to handle: NSObject, hiDPI: Bool) -> Bool {
        specs.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return false }
            return EKVirtualDisplayApplyModes(handle, base, Int32(buffer.count), hiDPI)
        }
    }

    /// The system terminated a virtual display (called on the main queue).
    func handleTermination(configID: UUID, token: UInt64) {
        guard let connection = withLock({ connections[configID] }), connection.token == token else { return }
        Log.error(Self.log, "macOS terminated virtual display \(connection.displayID) “\(connection.plan.name)”")
        if connection.config.isHiDPIMirrorHelper {
            if let record = withLock({ helpers.values.first { $0.helperConfigID == configID && $0.token == token } }) {
                if !DisplayProbe.isOnline(record.physicalID) || isSoftDisconnected(record.physicalID) {
                    // The panel is unplugged or soft-disconnected: nothing to repair, HiDPI returns when it reconnects.
                    teardownHelper(record, reason: .physicalLost)
                } else {
                    teardownHelper(record, reason: .helperLost)
                    noteAutoFailure(record.physicalKey)
                    AppState.shared.report(EkranError("macOS removed the HiDPI helper screen."),
                                           context: "HiDPI for “\(record.physicalName)”")
                    scheduleMirrorReconcile(after: 2)
                }
            } else {
                _ = withLock { connections.removeValue(forKey: configID) }
            }
        } else {
            _ = withLock { connections.removeValue(forKey: configID) }
            AppState.shared.mutate { $0.connectedVirtualScreens.removeValue(forKey: configID) }
            AppState.shared.report(EkranError("macOS removed the virtual screen."),
                                   context: "Virtual screen “\(connection.plan.name)”")
        }
        scheduleDisplayRefresh()
    }

    // MARK: - Utilities

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func makeToken() -> UInt64 {
        tokenCounter &+= 1
        return tokenCounter
    }

    /// Asks DisplayService to re-enumerate (coalesced).
    func scheduleDisplayRefresh() {
        refreshDebouncer.call { Services.display?.refresh() }
    }

    func scheduleScreenReconcile() {
        guard started else { return }
        screenReconcileDebouncer.call { [weak self] in self?.reconcileVirtualScreens() }
    }

    func scheduleMirrorReconcile(after delay: TimeInterval = 0) {
        guard started else { return }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scheduleMirrorReconcile() }
            return
        }
        mirrorReconcileDebouncer.call { [weak self] in self?.reconcileHiDPIMirrors() }
    }

    /// Serial numbers used by stored configs and live displays (optionally ignoring one config).
    func usedSerials(excluding configID: UUID? = nil) -> Set<UInt32> {
        var used = Set(SettingsStore.shared.settings.virtualScreens.filter { $0.id != configID }.map(\.serialNumber))
        for connection in withLock({ Array(connections.values) }) where connection.configID != configID {
            used.insert(connection.config.serialNumber)
        }
        return used
    }

    static func randomSerial(excluding used: Set<UInt32>) -> UInt32 {
        while true {
            let candidate = UInt32.random(in: 0x1000...0xFFFF_FFF0)
            if !used.contains(candidate) { return candidate }
        }
    }

    /// Name for a display: Ekran alias / system name (also for soft-disconnected displays, which DisplayService no
    /// longer lists), else the NSScreen name.
    func displayName(_ id: DisplayID) -> String {
        if let info = Services.display?.display(id: id) ?? AppState.shared.display(id) {
            return AppState.shared.displayName(info)
        }
        if let entry = Services.display?.disconnectedDisplays.first(where: { $0.id == id }) {
            if let alias = SettingsStore.shared.settings.displays[entry.key]?.alias, !alias.isEmpty { return alias }
            return entry.name
        }
        if let name = NSScreen.screen(for: id)?.localizedName, !name.isEmpty { return name }
        return "Display \(id)"
    }

    /// Switches the mode of one of Ekran's OWN displays (a HiDPI helper's "looks like" mode, a virtual screen's
    /// default resolution) through DisplayService (CoreGraphics if the service is unavailable). These switches are
    /// part of an automatic setup and such displays cannot lose their signal, so they are applied permanently without
    /// the "Keep this resolution?" confirmation. Refused for any other display: a `.never` switch of a physical
    /// display skips that confirmation and ends (or keeps) a change waiting for it. The one panel mode this service
    /// sets, the panel's confirmed mode after mirroring, goes through panelModeToRestore instead.
    func setMode(_ mode: DisplayMode, on id: DisplayID) throws {
        guard isOwnVirtualDisplay(id) else {
            throw EkranError("Display \(id) is not one of Ekran's virtual screens.")
        }
        guard let display = Services.display else {
            if DisplayProbe.selectMode(mode.spec, on: id) { return }
            throw EkranError("Could not switch to \(mode.resolutionLabel).")
        }
        try display.setMode(mode, for: id, confirmation: .never)
    }

    /// Mirrors through DisplayService (CoreGraphics if the service is unavailable). master nil = stop mirroring.
    func mirror(_ id: DisplayID, of master: DisplayID?) throws {
        if let display = Services.display {
            try display.mirror(id, of: master)
        } else if !DisplayProbe.configureMirror(id, of: master) {
            throw EkranError(master == nil ? "Could not stop mirroring." : "Could not set up mirroring.")
        }
    }
}

import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

// MARK: - HiDPI on any display (helper virtual screen + mirroring)
//
// Flow: validate → create a helper virtual screen with 2x modes in the panel's aspect ratio → wait until it is
// online → select the "looks like" mode on the helper → the physical display mirrors the helper (the helper is the
// master, so macOS renders at 2x and scales the image down onto the panel) → verify, keep the main display role
// and the position → persist DisplaySettings.hiDPIMirror and publish AppState.hiDPIMirrors.

extension VirtualScreenService {
    // MARK: Enable

    func enableHiDPIMirrorOnMain(_ physical: DisplayID, request: HiDPIMirrorConfig?, automatic: Bool) throws {
        guard isSupported else {
            throw EkranError("HiDPI mirroring needs virtual screens, which this version of macOS does not support.")
        }
        let info = Services.display?.display(id: physical) ?? AppState.shared.display(physical)
        let name = displayName(physical)
        guard DisplayProbe.isOnline(physical) else { throw EkranError("“\(name)” is not connected.") }
        // A soft-disconnected panel stays in CoreGraphics' online list, but it can't show anything. Its HiDPI setting
        // is kept and HiDPI comes back automatically once it is reconnected.
        if isSoftDisconnected(physical) {
            throw EkranError("“\(name)” is disconnected. Reconnect it to use HiDPI.")
        }
        if let existing = withLock({ helpers[physical] }) {
            throw EkranError(existing.phase == .pending
                ? "HiDPI is already being enabled for “\(name)”."
                : "HiDPI is already enabled for “\(name)”.")
        }
        if let until = deferredAutoEnable[physical] {
            if ProcessInfo.processInfo.systemUptime < until {
                if !automatic {
                    throw EkranError("HiDPI is already being enabled for “\(name)”.")
                }
            } else {
                deferredAutoEnable.removeValue(forKey: physical)
                syncPendingHiDPISetups()
            }
        }
        if isOwnVirtualDisplay(physical) || info?.kind == .virtual || DisplayProbe.isVirtualDevice(physical) {
            throw EkranError("“\(name)” is a virtual screen. HiDPI mirroring is only available for physical displays.")
        }
        if info?.kind == .builtIn || DisplayProbe.isBuiltIn(physical) {
            throw EkranError("“\(name)” is a built-in display, which already renders in HiDPI.")
        }
        if let kind = info?.kind, kind == .sidecar || kind == .airPlay {
            throw EkranError("HiDPI mirroring is not available for \(kind.label) displays.")
        }
        if DisplayProbe.mirrorMaster(of: physical) != nil {
            throw EkranError("“\(name)” is mirroring another display. Stop mirroring first.")
        }
        if DisplayProbe.isMirrorMaster(physical) {
            throw EkranError("Other displays are mirroring “\(name)”. Stop mirroring first.")
        }
        // A risky resolution of the panel is waiting for Keep / Revert: the helper would be sized around a mode the
        // user may still reject, and the setup gives the panel its own mode back without confirmation. Automatic
        // requests never get here with one pending; reconcileHiDPIMirrors waits until it is decided.
        if pendingModeChange(for: physical) != nil {
            throw EkranError("Keep or revert the new resolution of “\(name)” first.")
        }

        let key = info?.key ?? DisplayKey.make(for: physical)
        if AppState.shared.unconfirmedModeKeys.contains(key) {
            throw EkranError("An unconfirmed resolution of “\(name)” is still waiting to be restored. Try again in a moment.")
        }
        if !automatic { autoEnableFailures[key] = nil }

        guard var native = nativePixelSize(of: physical) else {
            throw EkranError("Could not determine the native resolution of “\(name)”.")
        }
        // Rotated panels: the helper must match the orientation the user sees (the current bounds), whether or not
        // the mode list already reports rotated sizes.
        let bounds = CGDisplayBounds(physical)
        if bounds.width > 0, bounds.height > 0, native.width != native.height,
           (bounds.height > bounds.width) != (native.height > native.width) {
            native = ResolutionSize(width: native.height, height: native.width)
        }
        let pointLimit = ModeLadder.maxPixelDimension / 2
        native = ResolutionSize(width: min(native.width, pointLimit), height: min(native.height, pointLimit))
        let refresh = currentRefreshRate(of: physical)

        var target = native
        if let request, request.width != nil || request.height != nil {
            if let size = Self.requestedSize(request) {
                target = size
            } else {
                Log.warning(Self.log, "Ignoring invalid HiDPI resolution \(request.width ?? 0)x\(request.height ?? 0) for “\(name)”; using the native resolution")
            }
        }

        let ladder = ModeLadder.helperLadder(native: native, target: target, pointLimit: pointLimit)
        let helperConfig = makeHelperConfig(physical: physical, key: key, name: name, native: native,
                                            target: target, ladder: ladder, refresh: refresh)
        let plan = VirtualDisplayPlan.make(config: helperConfig,
                                           ladder: ModeLadder.PointLadder(resolutions: ladder, preferred: target),
                                           includeLowResolution: false,
                                           sizeInMillimeters: helperPhysicalSize(physical: physical, native: native))
        let connection = try createDisplay(config: helperConfig, plan: plan)

        let record = HelperRecord(physicalID: physical, physicalKey: key, physicalName: name,
                                  helperConfigID: helperConfig.id, helperID: connection.displayID,
                                  token: connection.token, automatic: automatic, native: native,
                                  refreshRate: plan.refreshRate, phase: .pending, target: target)
        withLock { helpers[physical] = record }
        deferredAutoEnable.removeValue(forKey: physical)
        // Published right away so UI lists hide the helper while it is being set up; pendingHiDPISetups marks that
        // the setup has not finished yet (finalizeMirroring clears it once the setting is persisted).
        AppState.shared.mutate { state in
            state.hiDPIMirrors[physical] = connection.displayID
        }
        syncPendingHiDPISetups()
        Log.info(Self.log, "Enabling HiDPI for “\(name)” (display \(physical), native \(native.width)x\(native.height) @ \(Int(refresh)) Hz, looks like \(target.width)x\(target.height)) with helper display \(connection.displayID)\(automatic ? " [automatic]" : "")")
        waitForHelper(physical: physical, token: record.token, attempt: 0)
    }

    /// The "looks like" size stored in a HiDPI setting (nil = native resolution, or invalid values).
    static func requestedSize(_ setting: HiDPIMirrorConfig) -> ResolutionSize? {
        let pointLimit = ModeLadder.maxPixelDimension / 2
        guard let width = setting.width, let height = setting.height,
              width >= ModeLadder.minPointDimension, height >= ModeLadder.minPointDimension,
              width <= pointLimit, height <= pointLimit else { return nil }
        return ResolutionSize(width: width, height: height)
    }

    /// Switches a live helper to another "looks like" size if it offers that HiDPI mode.
    func switchHelper(_ record: HelperRecord, to size: ResolutionSize) -> Bool {
        let spec = DisplayModeSpec(width: size.width, height: size.height, hiDPI: true, refreshRate: record.refreshRate)
        if let mode = spec.bestMatch(in: Services.display?.modes(for: record.helperID, includeHidden: true) ?? []) {
            do {
                try setMode(mode, on: record.helperID)
            } catch {
                Log.warning(Self.log, "Could not switch the HiDPI helper of “\(record.physicalName)” to \(size.width)x\(size.height): \(error.localizedDescription)")
            }
            if Self.currentModeMatches(record.helperID, width: size.width, height: size.height, hiDPI: true) { return true }
        }
        return DisplayProbe.selectMode(spec, on: record.helperID)
    }

    /// Native panel size in pixels: DisplayService's native mode, else CoreGraphics' native flag, else the largest mode.
    func nativePixelSize(of id: DisplayID) -> ResolutionSize? {
        let modes = Services.display?.modes(for: id, includeHidden: true) ?? []
        if let native = modes.filter(\.isNative).max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            return ResolutionSize(width: native.pixelWidth, height: native.pixelHeight)
        }
        if let size = DisplayProbe.nativePixelSize(id) { return size }
        if let largest = modes.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            return ResolutionSize(width: largest.pixelWidth, height: largest.pixelHeight)
        }
        return nil
    }

    /// Current refresh rate (rounded; 60 when unknown).
    func currentRefreshRate(of id: DisplayID) -> Double {
        let reported = Services.display?.currentMode(for: id)?.refreshRate ?? 0
        let rate = reported > 0 ? reported : (DisplayProbe.currentRefreshRate(id) ?? 60)
        return max(1, rate.rounded())
    }

    /// Physical size reported by the helper: the panel's diagonal with the native aspect ratio.
    func helperPhysicalSize(physical: DisplayID, native: ResolutionSize) -> CGSize {
        let diagonal = DisplayProbe.physicalDiagonalInches(physical) ?? 27
        let divisor = ModeLadder.gcd(native.width, native.height)
        return ModeLadder.physicalSize(diagonalInches: diagonal, aspectWidth: native.width / divisor,
                                       aspectHeight: native.height / divisor)
    }

    /// Ephemeral config describing the helper (never stored in settings.virtualScreens). Its ID and serial number
    /// are derived from the physical display's key, so macOS sees the same helper identity on every launch.
    func makeHelperConfig(physical: DisplayID, key: DisplayKey, name: String, native: ResolutionSize,
                          target: ResolutionSize, ladder: [ResolutionSize], refresh: Double) -> VirtualScreenConfig {
        var id = StableHash.uuid(from: "ekran.hidpi-helper." + key.rawValue)
        if withLock({ connections[id] != nil }) {
            // Two panels reporting the same identity: keep both helpers apart.
            id = StableHash.uuid(from: "ekran.hidpi-helper.\(key.rawValue).\(physical)")
            if withLock({ connections[id] != nil }) { id = UUID() }
        }
        var serial = StableHash.helperSerial(for: key)
        let used = usedSerials()
        while serial == 0 || used.contains(serial) { serial = serial &+ 0x9E37_79B9 }

        let divisor = ModeLadder.gcd(native.width, native.height)
        let fitsNative = target.width <= native.width && target.height <= native.height
        let maxSize = fitsNative
            ? native
            : ResolutionSize(width: max(native.width, target.width), height: max(native.height, target.height))
        return VirtualScreenConfig(
            id: id,
            name: "\(name) HiDPI",
            aspectWidth: native.width / divisor,
            aspectHeight: native.height / divisor,
            maxWidth: maxSize.width,
            maxHeight: maxSize.height,
            defaultWidth: target.width,
            defaultHeight: target.height,
            hiDPI: true,
            refreshRate: refresh,
            diagonalInches: DisplayProbe.physicalDiagonalInches(physical) ?? 27,
            customResolutions: ladder,
            generateModeLadder: false,
            serialNumber: serial,
            connectOnLaunch: false,
            isHiDPIMirrorHelper: true,
            helperForDisplay: key
        )
    }

    // MARK: Asynchronous setup

    func pendingRecord(_ physical: DisplayID, token: UInt64) -> HelperRecord? {
        guard let record = withLock({ helpers[physical] }), record.token == token, record.phase == .pending else { return nil }
        return record
    }

    /// Ekran soft-disconnected the panel while its HiDPI setup was running: releases the helper without counting a
    /// failure or reporting an error (the setting is kept, so HiDPI returns once the panel is reconnected).
    /// Returns true if the setup was abandoned.
    func abandonSetupIfDisconnected(_ record: HelperRecord) -> Bool {
        guard isSoftDisconnected(record.physicalID) else { return false }
        Log.info(Self.log, "“\(record.physicalName)” was disconnected during its HiDPI setup; releasing the helper (HiDPI returns when it reconnects)")
        teardownHelper(record, reason: .physicalLost)
        return true
    }

    /// Polls every 0.25 s (up to ~4 s) until the helper is online and DisplayService lists its HiDPI mode.
    func waitForHelper(physical: DisplayID, token: UInt64, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let record = self.pendingRecord(physical, token: token) else { return }
            if self.abandonSetupIfDisconnected(record) { return }
            let online = DisplayProbe.isOnline(record.helperID)
            let mode = online ? self.helperMode(for: record) : nil
            if online && (mode != nil || attempt >= 16) {
                // Without a listed mode the CoreGraphics fallback selects it.
                self.beginMirroring(physical: physical, token: token, mode: mode)
            } else if attempt >= 16 {
                self.failHelperSetup(record, EkranError("The HiDPI helper screen did not come online."))
            } else {
                if attempt == 6 { Services.display?.refresh() }
                self.waitForHelper(physical: physical, token: token, attempt: attempt + 1)
            }
        }
    }

    /// The helper's HiDPI mode for the requested "looks like" size, else for the panel's native size.
    func helperMode(for record: HelperRecord) -> DisplayMode? {
        let modes = Services.display?.modes(for: record.helperID, includeHidden: true) ?? []
        guard !modes.isEmpty else { return nil }
        for size in [record.target, record.native] {
            let spec = DisplayModeSpec(width: size.width, height: size.height, hiDPI: true, refreshRate: record.refreshRate)
            if let mode = spec.bestMatch(in: modes) { return mode }
        }
        return nil
    }

    func beginMirroring(physical: DisplayID, token: UInt64, mode: DisplayMode?) {
        guard var record = pendingRecord(physical, token: token) else { return }
        if abandonSetupIfDisconnected(record) { return }
        let helper = record.helperID
        guard DisplayProbe.isOnline(physical) else {
            failHelperSetup(record, EkranError("The display was disconnected."))
            return
        }

        // 1. The "looks like" mode first, so the mirror set starts at the right size.
        do {
            record.target = try selectHelperMode(record, mode: mode)
        } catch {
            failHelperSetup(record, error)
            return
        }

        // 2. Remember the arrangement and the panel's own CONFIRMED mode (finalizeMirroring gives it back without a
        //    confirmation, so it must never be a mode still waiting for Keep / Revert). `physicalWasMain` is
        //    captured before mirroring: a teardown during the rest of the setup hands the main role back only if the
        //    panel really had it.
        record.physicalWasMain = DisplayProbe.isMain(physical)
        record.physicalOrigin = CGDisplayBounds(physical).origin
        record.pendingChangeAtStart = AppState.shared.pendingModeChanges[physical]
        record.physicalMode = (record.pendingChangeAtStart == nil && AppState.shared.unconfirmedModeKeys.contains(record.physicalKey))
            ? nil
            : confirmedMode(of: physical, pending: record.pendingChangeAtStart)
        withLock { helpers[physical] = record }

        // 3. The physical display mirrors the helper.
        do {
            try mirror(physical, of: helper)
        } catch {
            failHelperSetup(record, error)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.finalizeMirroring(physical: physical, token: token, attempt: 0)
        }
    }

    /// Selects the helper's HiDPI mode; returns the "looks like" size actually selected.
    func selectHelperMode(_ record: HelperRecord, mode: DisplayMode?) throws -> ResolutionSize {
        if let mode {
            let size = ResolutionSize(width: mode.width, height: mode.height)
            do {
                try setMode(mode, on: record.helperID)
                if Self.currentModeMatches(record.helperID, width: size.width, height: size.height, hiDPI: true) { return size }
            } catch {
                Log.warning(Self.log, "DisplayService could not select \(size.width)x\(size.height) on the HiDPI helper: \(error.localizedDescription)")
            }
        }
        for size in [record.target, record.native] {
            let spec = DisplayModeSpec(width: size.width, height: size.height, hiDPI: true, refreshRate: record.refreshRate)
            if DisplayProbe.selectMode(spec, on: record.helperID) { return size }
        }
        throw EkranError("Could not select a HiDPI resolution on the helper screen.")
    }

    /// Verifies the mirror, fixes up the arrangement and activates the record.
    func finalizeMirroring(physical: DisplayID, token: UInt64, attempt: Int) {
        guard var record = pendingRecord(physical, token: token) else { return }
        if abandonSetupIfDisconnected(record) { return }
        let helper = record.helperID
        guard DisplayProbe.isOnline(helper) else {
            failHelperSetup(record, EkranError("The HiDPI helper screen disappeared."))
            return
        }
        guard DisplayProbe.isOnline(physical) else {
            failHelperSetup(record, EkranError("The display was disconnected."))
            return
        }

        if DisplayProbe.mirrorMaster(of: physical) != helper {
            if attempt == 0 {
                Log.info(Self.log, "Mirroring “\(record.physicalName)” did not take effect through DisplayService; configuring it directly")
                DisplayProbe.configureMirror(physical, of: helper)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.finalizeMirroring(physical: physical, token: token, attempt: 1)
                }
            } else {
                failHelperSetup(record, EkranError("macOS did not let the display mirror its HiDPI helper screen."))
            }
            return
        }

        // The helper keeps the requested "looks like" mode (mirroring may renegotiate modes).
        if !Self.currentModeMatches(helper, width: record.target.width, height: record.target.height, hiDPI: true) {
            let spec = DisplayModeSpec(width: record.target.width, height: record.target.height, hiDPI: true,
                                       refreshRate: record.refreshRate)
            if let mode = spec.bestMatch(in: Services.display?.modes(for: helper, includeHidden: true) ?? []) {
                try? setMode(mode, on: helper)
            }
            if !Self.currentModeMatches(helper, width: record.target.width, height: record.target.height, hiDPI: true) {
                DisplayProbe.selectMode(spec, on: helper)
            }
        }

        // Keep the main display role and the position the physical display had.
        if record.physicalWasMain {
            let main = CGMainDisplayID()
            if main != helper && main != physical {
                do {
                    try Services.display?.setMainDisplay(helper)
                } catch {
                    Log.warning(Self.log, "Could not keep “\(record.physicalName)” as the main display: \(error.localizedDescription)")
                }
            }
        } else {
            let origin = CGDisplayBounds(helper).origin
            if abs(origin.x - record.physicalOrigin.x) > 0.5 || abs(origin.y - record.physicalOrigin.y) > 0.5 {
                do {
                    try Services.display?.setOrigins([helper: record.physicalOrigin])
                } catch {
                    Log.warning(Self.log, "Could not restore the position of “\(record.physicalName)”: \(error.localizedDescription)")
                }
            }
        }

        // The panel itself stays at its own (native) mode; only the helper renders at 2x. This restores the confirmed
        // mode the panel had, so it is applied without a "Keep this resolution?" confirmation.
        if let original = panelModeToRestore(record) {
            Log.info(Self.log, "Restoring the mode of “\(record.physicalName)” to \(original.pixelWidth)x\(original.pixelHeight) @ \(original.refreshLabel)")
            do {
                try Services.display?.setMode(original, for: physical, confirmation: .never)
            } catch {
                Log.warning(Self.log, "Could not restore the mode of “\(record.physicalName)”: \(error.localizedDescription)")
            }
        }

        record.phase = .active
        record.helperIsMain = DisplayProbe.isMain(helper) || CGMainDisplayID() == physical
        withLock { helpers[physical] = record }
        autoEnableFailures[record.physicalKey] = nil
        persistHiDPIMirror(record.physicalKey, enabled: true, size: record.target, helperConfigID: record.helperConfigID)
        AppState.shared.mutate { state in
            state.hiDPIMirrors[physical] = helper
        }
        syncPendingHiDPISetups()
        Log.info(Self.log, "HiDPI enabled for “\(record.physicalName)”: looks like \(record.target.width)x\(record.target.height) (\(record.target.width * 2)x\(record.target.height * 2) backing) @ \(Int(record.refreshRate)) Hz via helper display \(helper)")
        scheduleDisplayRefresh()
        // Picks up the next display waiting for automatic HiDPI, and re-verifies this one.
        scheduleMirrorReconcile(after: 1.0)
    }

    func failHelperSetup(_ record: HelperRecord, _ error: Error) {
        teardownHelper(record, reason: .setupFailed)
        noteAutoFailure(record.physicalKey)
        AppState.shared.report(error, context: "Could not enable HiDPI for “\(record.physicalName)”")
        scheduleMirrorReconcile(after: 1.0)
    }

    // MARK: Resolutions waiting for confirmation

    /// A risky resolution waiting for Keep / Revert (DisplayService publishes them in AppState.pendingModeChanges)
    /// on the panel or on its HiDPI helper. Helpers are never tentative, so in practice it is the panel's own.
    /// MAIN THREAD.
    func pendingModeChange(for physical: DisplayID) -> PendingModeChange? {
        let pending = AppState.shared.pendingModeChanges
        if let change = pending[physical] { return change }
        guard let helper = withLock({ helpers[physical]?.helperID }) ?? AppState.shared.hiDPIMirrors[physical] else {
            return nil
        }
        return pending[helper]
    }

    /// The panel's confirmed mode: its current mode or, while a risky resolution waits for Keep / Revert (`pending`),
    /// the mode a revert returns to (nil when that one is unknown).
    func confirmedMode(of physical: DisplayID, pending: PendingModeChange?) -> DisplayMode? {
        guard let display = Services.display else { return nil }
        guard let pending else { return display.currentMode(for: physical) }
        return pending.previous?.bestMatch(in: display.modes(for: physical, includeHidden: true))
    }

    /// The mode finalizeMirroring gives the panel back (permanently, without confirmation) when mirroring changed
    /// it, or nil to leave the panel's mode alone. Never a mode the user has not confirmed:
    ///  • while a risky resolution of the panel waits for Keep / Revert, DisplayService's confirmation owns the
    ///    panel's mode (a `.never` switch would end the countdown and save whatever it applies);
    ///  • a resolution that was waiting when mirroring began and has been kept since stays (`physicalMode` is the
    ///    mode from before it, which Keep replaced). Revert and the timeout already restored `physicalMode`.
    func panelModeToRestore(_ record: HelperRecord) -> DisplayMode? {
        guard let original = record.physicalMode,
              let current = Services.display?.currentMode(for: record.physicalID) else { return nil }
        guard current.pixelWidth != original.pixelWidth || current.pixelHeight != original.pixelHeight
                || abs(current.refreshRate - original.refreshRate) > 0.5 else { return nil }
        if pendingModeChange(for: record.physicalID) != nil || AppState.shared.unconfirmedModeKeys.contains(record.physicalKey) {
            Log.info(Self.log, "Leaving the mode of “\(record.physicalName)” alone: its new resolution is waiting to be kept or restored")
            return nil
        }
        if let earlier = record.pendingChangeAtStart, earlier.applied.matches(current) {
            Log.info(Self.log, "Leaving the mode of “\(record.physicalName)” alone: its new resolution \(earlier.applied.label) was kept")
            return nil
        }
        return original
    }

    // MARK: Disable / teardown

    /// Synchronous: when this returns, the panel no longer mirrors the helper, has the main display role back if
    /// its mirror set held it, and the helper display has been released. (DisplayService.disconnect relies on this:
    /// it disables the panel right afterwards and then restores the HiDPI preference, which `reconcileHiDPIMirrors`
    /// leaves alone while the panel is soft-disconnected.)
    func disableHiDPIMirrorOnMain(_ physical: DisplayID) {
        let record = withLock { helpers[physical] }
        let key = record?.physicalKey ?? Services.display?.display(id: physical)?.key ?? DisplayKey.make(for: physical)
        deferredAutoEnable.removeValue(forKey: physical)
        if let record {
            teardownHelper(record, reason: .userDisabled)
            Log.info(Self.log, "HiDPI disabled for “\(record.physicalName)”")
        }
        syncPendingHiDPISetups()
        autoEnableFailures[key] = nil
        if record != nil || DisplayProbe.isOnline(physical) || SettingsStore.shared.settings.displays[key] != nil {
            persistHiDPIMirror(key, enabled: false, size: nil, helperConfigID: nil)
        }
    }

    /// Removes a helper. Un-mirrors first when the physical display is still attached to it.
    func teardownHelper(_ record: HelperRecord, reason: TeardownReason) {
        switch reason {
        case .userDisabled, .setupFailed:
            detachPhysical(record)
        case .helperLost:
            // The mirror set dissolved with the helper; hand the main display role back to the panel.
            let physical = record.physicalID
            if mirrorSetHoldsMainRole(record), DisplayProbe.isOnline(physical), !isSoftDisconnected(physical),
               !DisplayProbe.isMain(physical) {
                do {
                    try Services.display?.setMainDisplay(physical)
                } catch {
                    Log.warning(Self.log, "Could not make “\(record.physicalName)” the main display again: \(error.localizedDescription)")
                }
            }
        case .physicalLost:
            // Nothing to give back: the panel is gone or soft-disconnected (a disabled panel is never reconfigured;
            // releasing the helper dissolves the mirror set).
            break
        }

        let released: Connection? = withLock {
            if helpers[record.physicalID]?.token == record.token { helpers.removeValue(forKey: record.physicalID) }
            guard connections[record.helperConfigID]?.token == record.token else { return nil }
            return connections.removeValue(forKey: record.helperConfigID)
        }
        AppState.shared.mutate { state in
            if state.hiDPIMirrors[record.physicalID] == record.helperID {
                state.hiDPIMirrors.removeValue(forKey: record.physicalID)
            }
        }
        syncPendingHiDPISetups()
        if let released {
            Log.info(Self.log, "Released HiDPI helper display \(released.displayID) of “\(record.physicalName)”")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.scheduleDisplayRefresh() }
    }

    /// Keeps `AppState.pendingHiDPISetups` derived from the single source of truth: displays with a `.pending`
    /// helper plus displays waiting in `deferredAutoEnable` for a helper rebuild. Main thread only.
    private func syncPendingHiDPISetups() {
        let pending = withLock {
            Set(helpers.values.filter { $0.phase == .pending }.map(\.physicalID))
        }.union(deferredAutoEnable.keys)
        AppState.shared.mutate { state in
            if state.pendingHiDPISetups != pending {
                state.pendingHiDPISetups = pending
            }
        }
    }

    /// Un-mirrors the physical display if it still mirrors the helper, and gives it the main display role back
    /// when the helper (the mirror set) had it. Must run while the helper still exists. A panel that is gone or
    /// soft-disconnected is left alone.
    func detachPhysical(_ record: HelperRecord) {
        let physical = record.physicalID
        let helper = record.helperID
        guard DisplayProbe.isOnline(physical), !isSoftDisconnected(physical) else { return }
        // Decided before un-mirroring: dissolving the set may move the main role elsewhere.
        let giveMainBack = mirrorSetHoldsMainRole(record)
        if DisplayProbe.mirrorMaster(of: physical) == helper {
            do {
                try mirror(physical, of: nil)
            } catch {
                Log.error(Self.log, "Could not stop mirroring “\(record.physicalName)”: \(error.localizedDescription)")
            }
            if DisplayProbe.mirrorMaster(of: physical) == helper {
                DisplayProbe.configureMirror(physical, of: nil)
            }
        }
        if giveMainBack, DisplayProbe.mirrorMaster(of: physical) == nil, !DisplayProbe.isMain(physical) {
            do {
                try Services.display?.setMainDisplay(physical)
            } catch {
                Log.warning(Self.log, "Could not make “\(record.physicalName)” the main display again: \(error.localizedDescription)")
            }
        }
    }

    /// Whether the panel's mirror set (helper + panel) holds the main display role, so the panel must get it back
    /// when the set dissolves. While an active helper is online its live state decides (the user may have moved
    /// the main role elsewhere since HiDPI was enabled); otherwise the state captured while it was known is used:
    /// `helperIsMain` (kept up to date while active) or, during setup, `physicalWasMain` (captured right before
    /// mirroring — still false when the setup never got that far, so a helper that never came online can never
    /// move the main display).
    func mirrorSetHoldsMainRole(_ record: HelperRecord) -> Bool {
        if CGMainDisplayID() == record.physicalID { return true }
        switch record.phase {
        case .active:
            return DisplayProbe.isOnline(record.helperID) ? DisplayProbe.isMain(record.helperID) : record.helperIsMain
        case .pending:
            // macOS may not have settled the main role of the new mirror set yet: the panel's role before counts.
            return record.physicalWasMain || DisplayProbe.isMain(record.helperID)
        }
    }

    // MARK: Reconciliation

    /// Keeps HiDPI mirrors consistent with the displays and the settings:
    ///  • physical display gone or soft-disconnected by Ekran → release its helper (setting stays enabled, HiDPI
    ///    returns when it reconnects);
    ///  • helper gone → clean up (setting stays enabled);
    ///  • setting turned off elsewhere → disable;
    ///  • mirroring changed outside Ekran → turn HiDPI off instead of fighting the change (re-mirror after wake);
    ///  • "looks like" mode changed on the helper → persist it;
    ///  • "looks like" size changed in the settings → switch the helper (or rebuild it if it lacks that size);
    ///  • connected display with HiDPI enabled but no helper → enable (one at a time, with failure back-off). This
    ///    also brings HiDPI back once a soft-disconnected panel is reconnected and drawable again.
    func reconcileHiDPIMirrors() {
        guard started else { return }
        defer { syncPendingHiDPISetups() }
        let online = Set(DisplayProbe.onlineDisplays())
        // Soft-disconnected panels stay in CoreGraphics' online list, so Ekran's own list decides.
        let disconnected = softDisconnectedDisplays()
        let displaySettings = SettingsStore.shared.settings.displays
        let records = withLock { Array(helpers.values) }

        for record in records where record.phase == .active {
            let physical = record.physicalID
            let helper = record.helperID
            // Checked first: a disconnected panel may still report the helper as its mirror master, or no master at
            // all — neither means the user changed the mirroring, so the setting must not be turned off.
            guard online.contains(physical), !disconnected.contains(physical) else {
                Log.info(Self.log, "“\(record.physicalName)” disconnected; releasing its HiDPI helper (HiDPI returns when it reconnects)")
                teardownHelper(record, reason: .physicalLost)
                continue
            }
            guard online.contains(helper) else {
                Log.error(Self.log, "The HiDPI helper of “\(record.physicalName)” disappeared")
                teardownHelper(record, reason: .helperLost)
                noteAutoFailure(record.physicalKey)
                continue
            }
            guard let setting = displaySettings[record.physicalKey]?.hiDPIMirror, setting.enabled else {
                Log.info(Self.log, "HiDPI for “\(record.physicalName)” was turned off in the settings")
                teardownHelper(record, reason: .userDisabled)
                continue
            }
            guard DisplayProbe.mirrorMaster(of: physical) == helper else {
                handleBrokenMirror(record)
                continue
            }

            var updated = record
            updated.mirrorBrokenSince = nil
            updated.remirrorAttempts = 0
            updated.helperIsMain = DisplayProbe.isMain(helper) || CGMainDisplayID() == physical
            let desired = Self.requestedSize(setting) ?? record.native
            if let current = DisplayProbe.currentPointSize(helper), current.isHiDPI, current.size != record.target {
                // The user picked another "looks like" mode on the helper: remember it.
                updated.target = current.size
                persistHiDPIMirror(record.physicalKey, enabled: true, size: current.size, helperConfigID: nil)
                Log.info(Self.log, "HiDPI resolution of “\(record.physicalName)” is now \(current.size.width)x\(current.size.height)")
            } else if desired != record.target {
                // The size was changed in the settings (Settings UI, preset, import).
                if switchHelper(record, to: desired) {
                    updated.target = desired
                    Log.info(Self.log, "HiDPI resolution of “\(record.physicalName)” changed to \(desired.width)x\(desired.height)")
                } else {
                    Log.info(Self.log, "Rebuilding the HiDPI helper of “\(record.physicalName)” for \(desired.width)x\(desired.height)")
                    // Mark pending before teardown so AppState.pendingHiDPISetups never flickers false across the gap.
                    deferredAutoEnable[physical] = ProcessInfo.processInfo.systemUptime + 1.0
                    syncPendingHiDPISetups()
                    teardownHelper(record, reason: .userDisabled)
                    scheduleMirrorReconcile(after: 1.2)
                    continue
                }
            }
            withLock {
                if helpers[physical]?.token == record.token { helpers[physical] = updated }
            }
        }

        // Automatic enabling, one display at a time (the next pass starts when this setup finishes). Soft-disconnected
        // panels keep their setting but wait until they are reconnected (DisplayService restores the preference
        // right after disconnecting a HiDPI panel; that must not rebuild a helper for the disabled panel).
        let now = ProcessInfo.processInfo.systemUptime
        deferredAutoEnable = deferredAutoEnable.filter { physical, until in
            guard until > now, online.contains(physical), !disconnected.contains(physical) else { return false }
            let key = Services.display?.display(id: physical)?.key ?? DisplayKey.make(for: physical)
            return displaySettings[key]?.hiDPIMirror?.enabled == true
        }
        loggedModeChangeHolds.formIntersection(AppState.shared.pendingModeChanges.values.map(\.id))
        guard !withLock({ helpers.values.contains { $0.phase == .pending } }) else { return }
        for physical in online.sorted()
        where !disconnected.contains(physical) && withLock({ helpers[physical] == nil }) && deferredAutoEnable[physical] == nil {
            let key = Services.display?.display(id: physical)?.key ?? DisplayKey.make(for: physical)
            guard let setting = displaySettings[key]?.hiDPIMirror, setting.enabled else { continue }
            guard !isBackedOff(key), isEligibleForAutomaticHiDPI(physical) else { continue }
            // A new resolution of the panel waits for Keep / Revert: wait for the decision instead of mirroring now
            // (not a failure). The $pendingModeChanges observer runs this pass again once it is decided.
            if let pending = pendingModeChange(for: physical) {
                if loggedModeChangeHolds.insert(pending.id).inserted {
                    Log.info(Self.log, "Automatic HiDPI for “\(displayName(physical))” waits until its new resolution is kept or reverted")
                }
                continue
            }
            if AppState.shared.unconfirmedModeKeys.contains(key) {
                if loggedUnconfirmedModeHolds.insert(key).inserted {
                    Log.info(Self.log, "Automatic HiDPI for “\(displayName(physical))” waits until its unconfirmed resolution is restored")
                }
                continue
            }
            do {
                try enableHiDPIMirrorOnMain(physical, request: setting, automatic: true)
                return
            } catch {
                noteAutoFailure(key)
                Log.error(Self.log, "Could not re-enable HiDPI for display \(physical): \(error.localizedDescription)")
            }
        }
    }

    /// The physical display stopped mirroring its helper. Transient states are ignored and breaks right after a
    /// wake are repaired (macOS may rebuild mirror sets); otherwise mirroring was changed deliberately (System
    /// Settings, another app, "stop mirroring") and HiDPI is turned off.
    func handleBrokenMirror(_ record: HelperRecord) {
        let now = Date()
        guard let since = record.mirrorBrokenSince else {
            withLock { helpers[record.physicalID]?.mirrorBrokenSince = now }
            scheduleMirrorReconcile(after: 2.0)
            return
        }
        guard now.timeIntervalSince(since) >= 1.5 else {
            scheduleMirrorReconcile(after: 2.0)
            return
        }
        if let wake = lastWakeAt, now.timeIntervalSince(wake) < 30, record.remirrorAttempts < 2 {
            Log.info(Self.log, "Re-establishing HiDPI mirroring of “\(record.physicalName)” after wake")
            do {
                try mirror(record.physicalID, of: record.helperID)
            } catch {
                Log.warning(Self.log, "Re-mirroring “\(record.physicalName)” failed: \(error.localizedDescription)")
            }
            if DisplayProbe.mirrorMaster(of: record.physicalID) != record.helperID {
                DisplayProbe.configureMirror(record.physicalID, of: record.helperID)
            }
            withLock {
                helpers[record.physicalID]?.remirrorAttempts = record.remirrorAttempts + 1
                helpers[record.physicalID]?.mirrorBrokenSince = nil
            }
            scheduleMirrorReconcile(after: 2.0)
            return
        }
        Log.info(Self.log, "“\(record.physicalName)” no longer mirrors its HiDPI helper; turning HiDPI off")
        teardownHelper(record, reason: .userDisabled)
        persistHiDPIMirror(record.physicalKey, enabled: false, size: nil, helperConfigID: nil)
        AppState.shared.notify("HiDPI for “\(record.physicalName)” was turned off because its mirroring was changed.")
    }

    /// An external display that can get a helper right now: not soft-disconnected, not part of a mirror set, and
    /// drawable or asleep (a panel switched off in software — or still coming back after being reconnected — is
    /// picked up by the reconciliation that follows the display change that turns it back on).
    func isEligibleForAutomaticHiDPI(_ id: DisplayID) -> Bool {
        if isSoftDisconnected(id) { return false }
        if isOwnVirtualDisplay(id) || DisplayProbe.isBuiltIn(id) || DisplayProbe.isVirtualDevice(id) { return false }
        if let kind = (Services.display?.display(id: id) ?? AppState.shared.display(id))?.kind,
           kind != .external && kind != .unknown {
            return false
        }
        guard DisplayProbe.mirrorMaster(of: id) == nil, !DisplayProbe.isMirrorMaster(id) else { return false }
        return !DisplayProbe.isSwitchedOff(id)
    }

    // MARK: Soft-disconnected displays

    /// Displays Ekran soft-disconnected (DisplayService's thread-safe list). They stay in CoreGraphics' online list
    /// but are inactive, so they are treated like unplugged displays for HiDPI purposes.
    func softDisconnectedDisplays() -> Set<DisplayID> {
        Set(Services.display?.disconnectedDisplays.map(\.id) ?? [])
    }

    func isSoftDisconnected(_ id: DisplayID) -> Bool {
        Services.display?.disconnectedDisplays.contains { $0.id == id } ?? false
    }

    // MARK: Persistence & back-off

    func persistHiDPIMirror(_ key: DisplayKey, enabled: Bool, size: ResolutionSize?, helperConfigID: UUID?) {
        SettingsStore.shared.updateDisplay(key) { display in
            var mirror = display.hiDPIMirror ?? HiDPIMirrorConfig(enabled: enabled)
            mirror.enabled = enabled
            if let size {
                mirror.width = size.width
                mirror.height = size.height
            }
            if let helperConfigID { mirror.helperVirtualScreenID = helperConfigID }
            display.hiDPIMirror = mirror
        }
    }

    static let failureWindow: TimeInterval = 300
    static let failureLimit = 3

    func noteAutoFailure(_ key: DisplayKey) {
        let now = Date()
        var failures = (autoEnableFailures[key] ?? []).filter { now.timeIntervalSince($0) < Self.failureWindow }
        failures.append(now)
        autoEnableFailures[key] = failures
        if failures.count == Self.failureLimit {
            Log.warning(Self.log, "HiDPI for \(key) failed \(failures.count) times; automatic re-enabling paused for \(Int(Self.failureWindow / 60)) minutes")
        }
    }

    func isBackedOff(_ key: DisplayKey) -> Bool {
        let now = Date()
        return (autoEnableFailures[key] ?? []).filter { now.timeIntervalSince($0) < Self.failureWindow }.count >= Self.failureLimit
    }
}

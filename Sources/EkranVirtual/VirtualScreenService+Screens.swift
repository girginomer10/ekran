import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

// MARK: - User virtual screens

extension VirtualScreenService {
    // MARK: Config management

    func addOnMain(_ input: VirtualScreenConfig) -> VirtualScreenConfig {
        var config = input
        config.isHiDPIMirrorHelper = false
        config.helperForDisplay = nil
        let trimmed = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.name = trimmed.isEmpty ? "Virtual Screen" : trimmed
        config.maxWidth = max(config.maxWidth, ModeLadder.minPointDimension)
        config.maxHeight = max(config.maxHeight, ModeLadder.minPointDimension)
        if config.aspectWidth <= 0 || config.aspectHeight <= 0 {
            let divisor = ModeLadder.gcd(config.maxWidth, config.maxHeight)
            config.aspectWidth = config.maxWidth / divisor
            config.aspectHeight = config.maxHeight / divisor
        }
        if !(config.refreshRate > 0) { config.refreshRate = 60 }
        if !(config.diagonalInches > 0) { config.diagonalInches = 27 }

        // Templates are static values: adding one twice would reuse its ID and serial number.
        let stored = SettingsStore.shared.settings.virtualScreens
        if stored.contains(where: { $0.id == config.id }) || withLock({ connections[config.id] != nil }) {
            config.id = UUID()
        }
        let used = usedSerials()
        if config.serialNumber == 0 || used.contains(config.serialNumber) {
            config.serialNumber = Self.randomSerial(excluding: used)
        }

        SettingsStore.shared.update { $0.virtualScreens.append(config) }
        Log.info(Self.log, "Added virtual screen “\(config.name)” (max \(config.maxWidth)x\(config.maxHeight)\(config.hiDPI ? " HiDPI" : ""), \(Int(config.refreshRate)) Hz)")
        return config
    }

    func updateOnMain(_ input: VirtualScreenConfig) {
        // Values are stored as given (the Settings UI may be mid-edit); they are clamped when the display is built.
        var config = input
        config.isHiDPIMirrorHelper = false
        config.helperForDisplay = nil
        guard SettingsStore.shared.settings.virtualScreens.contains(where: { $0.id == config.id }) else {
            Log.info(Self.log, "update() for an unknown virtual screen; adding “\(config.name)”")
            _ = addOnMain(config)
            return
        }
        let used = usedSerials(excluding: config.id)
        if config.serialNumber == 0 || used.contains(config.serialNumber) {
            config.serialNumber = Self.randomSerial(excluding: used)
        }
        SettingsStore.shared.update { settings in
            if let index = settings.virtualScreens.firstIndex(where: { $0.id == config.id }) {
                settings.virtualScreens[index] = config
            }
        }
        // Changes that do not affect the display apply right away; rebuilds are debounced so rapid edits
        // (typing a name, dragging a slider) recreate the display only once.
        if let live = withLock({ connections[config.id] }), !Self.requiresReconnect(live.config, config),
           !Self.defaultResolutionChanged(live.config, config) {
            withLock { connections[config.id]?.config = config }
        }
        scheduleScreenReconcile()
    }

    func removeOnMain(_ configID: UUID) {
        disconnectOnMain(configID, userInitiated: true)
        let name = SettingsStore.shared.settings.virtualScreens.first { $0.id == configID }?.name
        SettingsStore.shared.update { $0.virtualScreens.removeAll { $0.id == configID } }
        if let name { Log.info(Self.log, "Removed virtual screen “\(name)”") }
    }

    // MARK: Connect / disconnect

    @discardableResult
    func connectOnMain(_ configID: UUID) throws -> DisplayID {
        guard isSupported else { throw EkranError("Virtual screens are not supported on this version of macOS.") }
        pendingReconnects.remove(configID)
        if let existing = withLock({ connections[configID]?.displayID }) { return existing }
        guard let config = SettingsStore.shared.settings.virtualScreens.first(where: { $0.id == configID }) else {
            throw EkranError("This virtual screen no longer exists.")
        }

        let plan = VirtualDisplayPlan.make(for: config)
        let connection = try createDisplay(config: config, plan: plan)
        AppState.shared.mutate { $0.connectedVirtualScreens[configID] = connection.displayID }
        Log.info(Self.log, "Connected virtual screen “\(plan.name)” as display \(connection.displayID)")
        selectPreferredMode(configID: configID, token: connection.token, displayID: connection.displayID,
                            spec: plan.preferredSpec, attempt: 0)
        return connection.displayID
    }

    func disconnectOnMain(_ configID: UUID, userInitiated: Bool) {
        if userInitiated { pendingReconnects.remove(configID) }
        let removed: Connection? = withLock {
            guard let connection = connections[configID], !connection.config.isHiDPIMirrorHelper else { return nil }
            return connections.removeValue(forKey: configID)
        }
        guard let removed else { return }
        AppState.shared.mutate { $0.connectedVirtualScreens.removeValue(forKey: configID) }
        Log.info(Self.log, "Disconnected virtual screen “\(removed.plan.name)” (display \(removed.displayID))")
        // `removed` holds the last strong reference to the CGVirtualDisplay; it is destroyed when this scope ends.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.scheduleDisplayRefresh() }
    }

    func toggleOnMain(_ configID: UUID) {
        if withLock({ connections[configID] != nil }) {
            disconnectOnMain(configID, userInitiated: true)
            return
        }
        do {
            try connectOnMain(configID)
        } catch {
            let name = SettingsStore.shared.settings.virtualScreens.first { $0.id == configID }?.name ?? "virtual screen"
            AppState.shared.report(error, context: "Could not connect “\(name)”")
        }
    }

    /// Rebuilds a connected screen with its latest stored config.
    func reconnect(_ configID: UUID, reason: String) {
        guard let connection = withLock({ connections[configID] }) else { return }
        Log.info(Self.log, "Rebuilding virtual screen “\(connection.plan.name)” (\(reason))")
        disconnectOnMain(configID, userInitiated: false)
        pendingReconnects.insert(configID)
        // The new display reuses the old identity (vendor/product/serial): give WindowServer a moment to drop it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.started, self.pendingReconnects.remove(configID) != nil else { return }
            guard let latest = SettingsStore.shared.settings.virtualScreens.first(where: { $0.id == configID }) else { return }
            do {
                try self.connectOnMain(configID)
            } catch {
                AppState.shared.report(error, context: "Could not reconnect virtual screen “\(latest.name)”")
            }
        }
    }

    // MARK: Default resolution

    /// Polls (every 0.25 s, up to ~3 s) until the new display is online and its mode list is known, then selects
    /// the preferred mode.
    func selectPreferredMode(configID: UUID, token: UInt64, displayID: DisplayID, spec: DisplayModeSpec, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let connection = self.withLock({ self.connections[configID] }), connection.token == token else { return }
            let name = connection.plan.name
            let online = DisplayProbe.isOnline(displayID)

            if online, let mode = self.bestMode(for: spec, on: displayID, allowAlternate: attempt >= 4) {
                do {
                    try self.setMode(mode, on: displayID)
                    if !Self.currentModeMatches(displayID, width: mode.width, height: mode.height, hiDPI: mode.isHiDPI) {
                        DisplayProbe.selectMode(mode.spec, on: displayID)
                    }
                    Log.info(Self.log, "“\(name)”: selected \(mode.width)x\(mode.height)\(mode.isHiDPI ? " HiDPI" : "") @ \(mode.refreshLabel)")
                } catch {
                    Log.error(Self.log, "“\(name)”: could not select its default resolution: \(error.localizedDescription)")
                }
                self.scheduleDisplayRefresh()
                return
            }

            if attempt == 4 { Services.display?.refresh() }
            guard attempt >= 12 else {
                self.selectPreferredMode(configID: configID, token: token, displayID: displayID, spec: spec, attempt: attempt + 1)
                return
            }

            // ~3 s and DisplayService still does not list the mode: use CoreGraphics directly.
            let alternate = DisplayModeSpec(width: spec.width, height: spec.height, hiDPI: !spec.hiDPI, refreshRate: spec.refreshRate)
            if online, DisplayProbe.selectMode(spec, on: displayID) || DisplayProbe.selectMode(alternate, on: displayID) {
                Log.info(Self.log, "“\(name)”: selected \(spec.label) through CoreGraphics")
            } else if online {
                Log.warning(Self.log, "“\(name)”: default resolution \(spec.label) is not available")
            } else {
                Log.warning(Self.log, "“\(name)”: display \(displayID) did not come online within 3 seconds")
            }
            self.scheduleDisplayRefresh()
        }
    }

    /// Mode matching `spec` from DisplayService (optionally the 1x/HiDPI alternate of the same size).
    func bestMode(for spec: DisplayModeSpec, on id: DisplayID, allowAlternate: Bool) -> DisplayMode? {
        let modes = Services.display?.modes(for: id, includeHidden: true) ?? []
        guard !modes.isEmpty else { return nil }
        if let exact = spec.bestMatch(in: modes) { return exact }
        guard allowAlternate else { return nil }
        let alternate = DisplayModeSpec(width: spec.width, height: spec.height, hiDPI: !spec.hiDPI, refreshRate: spec.refreshRate)
        return alternate.bestMatch(in: modes)
    }

    static func currentModeMatches(_ id: DisplayID, width: Int, height: Int, hiDPI: Bool) -> Bool {
        guard let current = DisplayProbe.currentPointSize(id) else { return false }
        return current.size.width == width && current.size.height == height && current.isHiDPI == hiDPI
    }

    // MARK: Reconciliation with settings

    /// Applies external edits of SettingsStore.settings.virtualScreens to the live displays: deleted configs are
    /// disconnected, mode-affecting changes rebuild the display, other changes are adopted in place.
    func reconcileVirtualScreens() {
        guard started else { return }
        var storedByID: [UUID: VirtualScreenConfig] = [:]
        for config in SettingsStore.shared.settings.virtualScreens where storedByID[config.id] == nil {
            storedByID[config.id] = config
        }
        let live = withLock { connections.values.filter { !$0.config.isHiDPIMirrorHelper } }
        for connection in live {
            let configID = connection.configID
            guard let latest = storedByID[configID] else {
                Log.info(Self.log, "Virtual screen “\(connection.plan.name)” was deleted; disconnecting it")
                disconnectOnMain(configID, userInitiated: true)
                continue
            }
            guard latest != connection.config else { continue }

            if Self.requiresReconnect(connection.config, latest) {
                reconnect(configID, reason: "configuration changed")
            } else if Self.defaultResolutionChanged(connection.config, latest) {
                // A new default only needs a rebuild if the live display does not offer it yet.
                let plan = VirtualDisplayPlan.make(for: latest)
                if Set(plan.pixelSizes) == Set(connection.plan.pixelSizes) && plan.maxPixels == connection.plan.maxPixels {
                    withLock {
                        connections[configID]?.config = latest
                        connections[configID]?.plan = plan
                    }
                    selectPreferredMode(configID: configID, token: connection.token, displayID: connection.displayID,
                                        spec: plan.preferredSpec, attempt: 0)
                } else {
                    reconnect(configID, reason: "default resolution changed")
                }
            } else {
                withLock { connections[configID]?.config = latest }
            }
        }
        syncConnectedScreensState()
    }

    /// Fields that require recreating the CGVirtualDisplay.
    static func requiresReconnect(_ a: VirtualScreenConfig, _ b: VirtualScreenConfig) -> Bool {
        a.name != b.name
            || a.aspectWidth != b.aspectWidth || a.aspectHeight != b.aspectHeight
            || a.maxWidth != b.maxWidth || a.maxHeight != b.maxHeight
            || a.hiDPI != b.hiDPI
            || abs(a.refreshRate - b.refreshRate) > 0.001
            || abs(a.diagonalInches - b.diagonalInches) > 0.001
            || a.customResolutions != b.customResolutions
            || a.generateModeLadder != b.generateModeLadder
            || a.serialNumber != b.serialNumber
    }

    static func defaultResolutionChanged(_ a: VirtualScreenConfig, _ b: VirtualScreenConfig) -> Bool {
        a.defaultWidth != b.defaultWidth || a.defaultHeight != b.defaultHeight
    }

    /// Makes AppState.connectedVirtualScreens match the live user screens.
    func syncConnectedScreensState() {
        let map: [UUID: DisplayID] = withLock {
            var result: [UUID: DisplayID] = [:]
            for connection in connections.values where !connection.config.isHiDPIMirrorHelper {
                result[connection.configID] = connection.displayID
            }
            return result
        }
        AppState.shared.mutate { state in
            if state.connectedVirtualScreens != map { state.connectedVirtualScreens = map }
        }
    }
}

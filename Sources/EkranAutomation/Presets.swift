import Foundation
import CoreGraphics
import EkranCore

/// Configuration presets: snapshot of the whole display setup and its staged re-application.
/// All methods run on the main thread.
final class PresetEngine {
    private unowned let protection: ConfigurationProtection
    private let registry = SequenceRegistry()
    private var current: ActionSequence?

    init(protection: ConfigurationProtection) {
        self.protection = protection
    }

    var isApplying: Bool { current != nil }

    func stop() {
        current?.cancel()
        current = nil
        registry.cancelAll()
    }

    // MARK: Save / delete

    /// Snapshot of the current configuration (not stored).
    func snapshot(named rawName: String) -> ConfigurationPreset {
        let state = AppState.shared
        let settings = SettingsStore.shared.settings
        let helpers = Displays.helperIDs
        var displays: [DisplayKey: DisplaySnapshot] = [:]

        for info in state.displays where !helpers.contains(info.id) {
            var snap = DisplaySnapshot()
            snap.name = state.displayName(info)
            snap.connected = true
            let helperID = state.hiDPIMirrors[info.id]

            // Mode: what the user sees (the HiDPI helper's mode while HiDPI mirroring is active).
            if let helperID {
                snap.mode = Services.display.currentMode(for: helperID)?.spec
            } else {
                snap.mode = (Services.display.currentMode(for: info.id) ?? info.currentMode)?.spec
            }

            // Origin: HiDPI-mirrored displays are positioned through their helper; mirrors follow their master.
            if let helperID, let helper = state.display(helperID) {
                snap.origin = PointSpec(helper.bounds.origin)
            } else if info.mirrorMaster == nil {
                snap.origin = PointSpec(info.bounds.origin)
            }
            snap.rotation = info.rotation

            if let master = info.mirrorMaster, master != helperID {
                // Mirroring another display's HiDPI set is stored as mirroring that physical display.
                let masterPhysical = Displays.physical(for: master)
                snap.mirrorOf = state.display(masterPhysical)?.key
            }

            if info.kind != .virtual {
                if helperID != nil {
                    var config = settings.displays[info.key]?.hiDPIMirror ?? HiDPIMirrorConfig()
                    config.enabled = true
                    if let mode = snap.mode {
                        config.width = mode.width
                        config.height = mode.height
                    }
                    snap.hiDPIMirror = config
                } else {
                    // Explicit "off" so applying the preset turns HiDPI mirroring off again.
                    snap.hiDPIMirror = HiDPIMirrorConfig(enabled: false)
                }
            }

            let control = state.control(info.id)
            if Services.brightness.backend(for: info.id) != .none {
                snap.brightness = Services.brightness.brightness(for: info.id)
            }
            snap.contrast = control.contrast
            snap.colorAdjustment = SettingsStore.shared.displaySettings(for: info.key).colorAdjustment
            snap.colorProfilePath = Services.color.currentProfile(for: info.id)?.path
            snap.hdrEnabled = info.supportsHDR ? info.isHDREnabled : nil
            displays[info.key] = snap
        }

        for disconnected in state.disconnectedDisplays where displays[disconnected.key] == nil {
            displays[disconnected.key] = DisplaySnapshot(name: disconnected.name, connected: false)
        }

        let helperConfigs = Set(settings.virtualScreens.filter(\.isHiDPIMirrorHelper).map(\.id))
        let connectedVirtual = state.connectedVirtualScreens.keys
            .filter { !helperConfigs.contains($0) }
            .sorted { $0.uuidString < $1.uuidString }
        let hasConnectionState = displays.values.contains { $0.connected == false } || !connectedVirtual.isEmpty

        var name = rawName.trimmed
        if name.isEmpty { name = "Preset \(settings.presets.count + 1)" }
        return ConfigurationPreset(name: name, displays: displays, mainDisplay: Displays.mainPhysicalKey,
                                   connectedVirtualScreens: connectedVirtual, includesConnections: hasConnectionState)
    }

    @discardableResult
    func save(named name: String) -> ConfigurationPreset {
        let preset = snapshot(named: name)
        SettingsStore.shared.update { $0.presets.append(preset) }
        Log.info(automationLog, "Saved preset “\(preset.name)” (\(preset.displays.count) display(s))")
        return preset
    }

    /// Replaces the captured state of an existing preset (keeps its ID, name and included parts).
    @discardableResult
    func update(_ presetID: UUID) -> ConfigurationPreset? {
        guard let existing = SettingsStore.shared.settings.presets.first(where: { $0.id == presetID }) else { return nil }
        let fresh = snapshot(named: existing.name)
        var updated = existing
        updated.displays = fresh.displays
        updated.mainDisplay = fresh.mainDisplay
        updated.connectedVirtualScreens = fresh.connectedVirtualScreens
        updated.createdAt = Date()
        SettingsStore.shared.update { s in
            if let index = s.presets.firstIndex(where: { $0.id == presetID }) { s.presets[index] = updated }
        }
        Log.info(automationLog, "Updated preset “\(updated.name)”")
        return updated
    }

    func delete(_ presetID: UUID) {
        guard let preset = SettingsStore.shared.settings.presets.first(where: { $0.id == presetID }) else { return }
        SettingsStore.shared.update { $0.presets.removeAll { $0.id == presetID } }
        Log.info(automationLog, "Deleted preset “\(preset.name)”")
    }

    // MARK: Apply

    /// Collects failures of one application.
    private final class Run {
        let preset: ConfigurationPreset
        var failures: [String] = []
        /// Displays (re)connected in this run that must come online before continuing.
        var awaitedKeys: [DisplayKey] = []
        /// Something was connected or disconnected in the connections steps.
        var topologyChanged = false
        /// The display disconnected by the last disconnect step (waited for before the next one).
        var pendingDisconnect: DisplayKey?
        /// Physical displays whose HiDPI mirroring was requested (the setup finishes asynchronously).
        var hiDPIRequested: [DisplayID] = []

        init(_ preset: ConfigurationPreset) { self.preset = preset }

        /// Runs `action`; reports errors to the user. Returns true on success.
        @discardableResult
        func attempt(_ what: String, _ action: () throws -> Void) -> Bool {
            do {
                try action()
                return true
            } catch {
                failures.append(what)
                AppState.shared.report(error, context: "Preset “\(preset.name)” – \(what)")
                return false
            }
        }

        /// Snapshots of displays meant to be online.
        var onlineSnapshots: [(DisplayKey, DisplaySnapshot)] {
            preset.displays.filter { $0.value.connected != false }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        }
    }

    /// Applies a preset step by step. `completion(success)` runs on the main thread when done (also when
    /// the application is cancelled by a newer one).
    func apply(_ presetID: UUID, completion: ((Bool) -> Void)? = nil) {
        MainThread.run { self.applyOnMain(presetID, completion: completion) }
    }

    private func applyOnMain(_ presetID: UUID, completion: ((Bool) -> Void)?) {
        guard let preset = SettingsStore.shared.settings.presets.first(where: { $0.id == presetID }) else {
            AppState.shared.report(EkranError("This preset no longer exists."), context: "Apply preset")
            completion?(false)
            return
        }
        guard Displays.servicesReady else {
            AppState.shared.report(EkranError("Ekran is still starting up."), context: "Apply preset “\(preset.name)”")
            completion?(false)
            return
        }
        if let running = current {
            Log.info(automationLog, "Cancelling \(running.name) — another preset was requested")
            running.cancel()
        }
        Log.info(automationLog, "Applying preset “\(preset.name)”")
        let run = Run(preset)
        let sequence = ActionSequence(name: "Preset “\(preset.name)”")
        protection.beginSuppression()

        if preset.includesConnections {
            sequence.then("reconnect displays") { [unowned self] in self.connectDisplays(run) ? 0.5 : 0 }
            sequence.waitUntil("wait for reconnected displays", timeout: 5) {
                run.awaitedKeys.allSatisfy { AppState.shared.display(key: $0) != nil }
            }
            // One display at a time: every disconnect changes which displays remain, so the shared rule
            // (AppState.disconnectBlockReason) is checked against the current topology before each one. The display
            // service tears HiDPI mirroring down itself (and brings it back on reconnect).
            let toDisconnect = preset.displays.filter { $0.value.connected == false }.map(\.key).sorted()
            for key in toDisconnect {
                sequence.then("disconnect \(Displays.name(forKey: key))") { [unowned self] in
                    self.disconnectDisplay(key, run) ? 0.3 : 0
                }
                sequence.waitUntil("wait for the disconnect", timeout: 4) {
                    guard let pending = run.pendingDisconnect else { return true }
                    guard AppState.shared.display(key: pending) == nil else { return false }
                    run.pendingDisconnect = nil
                    return true
                }
            }
            sequence.then("disconnect virtual screens") { [unowned self] in
                // Settle after any topology change (also after connects alone, so modes are listed correctly).
                let disconnected = self.disconnectVirtualScreens(run)
                return disconnected || run.topologyChanged ? 1.5 : 0
            }
        }
        // Steps that define the layout report it to protection, which records the result as the protected state.
        if preset.includesModes {
            sequence.then("HiDPI mirroring") { [unowned self] in self.layoutStep(self.applyHiDPIMirroring(run)) ? 1.0 : 0 }
            // The virtual screen service sets HiDPI mirroring up asynchronously (helper screen → mode → mirror →
            // position fix-ups); later steps need the final topology.
            sequence.waitUntil("wait for HiDPI mirroring", timeout: 10) {
                run.hiDPIRequested.allSatisfy { Displays.hiDPISetupSettled($0) }
            }
            sequence.then("settle HiDPI mirroring") { run.hiDPIRequested.isEmpty ? 0 : 1.5 }
            sequence.then("resolution and rotation") { [unowned self] in self.applyModes(run) ? 1.5 : 0 }
            sequence.then("mirroring") { [unowned self] in self.layoutStep(self.applyMirroring(run)) ? 1.5 : 0 }
        }
        if preset.includesArrangement {
            sequence.then("arrangement") { [unowned self] in self.layoutStep(self.applyArrangement(run)) ? 1.0 : 0 }
            sequence.then("main display") { [unowned self] in self.layoutStep(self.applyMainDisplay(run)) ? 1.0 : 0 }
        }
        if preset.includesBrightness {
            sequence.then("brightness") { [unowned self] in self.applyBrightness(run) ? 0.3 : 0 }
        }
        if preset.includesColor {
            sequence.then("color") { [unowned self] in self.applyColor(run) ? 0.5 : 0 }
        }
        sequence.then("finish") {
            Services.osd?.showText("Applied “\(preset.name)”", symbol: "square.stack.3d.up.fill", on: Displays.mainID)
            return 0
        }

        current = sequence
        registry.run(sequence) { [weak self] cancelled in
            guard let self else { return }
            if self.current === sequence { self.current = nil }
            self.protection.endSuppression(verify: !cancelled)
            if cancelled {
                Log.info(automationLog, "Preset “\(preset.name)” cancelled")
            } else if run.failures.isEmpty {
                Log.info(automationLog, "Preset “\(preset.name)” applied")
            } else {
                Log.error(automationLog, "Preset “\(preset.name)” applied with errors: \(run.failures.joined(separator: "; "))")
            }
            completion?(!cancelled && run.failures.isEmpty)
        }
    }

    // MARK: Steps (each returns true when it changed something, so the chain waits for the system to settle)

    /// Marks an intended main display / mirroring / arrangement change for configuration protection.
    private func layoutStep(_ changed: Bool) -> Bool {
        if changed { protection.noteUserChange() }
        return changed
    }

    private func virtualScreenConfigs() -> [VirtualScreenConfig] {
        SettingsStore.shared.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }
    }

    /// Reconnects displays and connects virtual screens the preset wants online (before anything is disconnected,
    /// so the last remaining display is never taken away).
    private func connectDisplays(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.preset.displays where snap.connected == true {
            guard let disconnected = state.disconnectedDisplays.first(where: { $0.key == key }) else { continue }
            if run.attempt("reconnect \(disconnected.name)", { try Services.display.reconnect(disconnected.id) }) {
                run.awaitedKeys.append(key)
                changed = true
            }
        }
        if let wanted = run.preset.connectedVirtualScreens {
            for config in virtualScreenConfigs() where wanted.contains(config.id) && !Services.virtualScreens.isConnected(config.id) {
                if run.attempt("connect “\(config.name)”", { _ = try Services.virtualScreens.connect(config.id) }) {
                    changed = true
                }
            }
        }
        if changed { run.topologyChanged = true }
        return changed
    }

    /// Soft-disconnects one display the preset wants offline. The shared rule is checked before anything happens;
    /// a refusal is reported as a failure of this preset. Returns true when the display was disconnected.
    private func disconnectDisplay(_ key: DisplayKey, _ run: Run) -> Bool {
        let state = AppState.shared
        // Already offline (or a HiDPI helper's physical key that is gone): nothing to do.
        guard let info = state.display(key: key), !Displays.isHelper(info.id) else { return false }
        let name = Displays.name(info)
        let disconnected = run.attempt("disconnect \(name)") {
            if let reason = state.disconnectBlockReason(for: info.id) { throw EkranError(reason) }
            try Services.display.disconnect(info.id)
        }
        guard disconnected else { return false }
        run.pendingDisconnect = key
        run.topologyChanged = true
        return true
    }

    /// Disconnects Ekran's virtual screens the preset wants offline.
    private func disconnectVirtualScreens(_ run: Run) -> Bool {
        var changed = false
        if let wanted = run.preset.connectedVirtualScreens {
            for config in virtualScreenConfigs() where !wanted.contains(config.id) && Services.virtualScreens.isConnected(config.id) {
                Services.virtualScreens.disconnect(config.id)
                changed = true
            }
        }
        return changed
    }

    private func applyHiDPIMirroring(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.onlineSnapshots {
            guard let config = snap.hiDPIMirror, let info = state.display(key: key), info.kind != .virtual else { continue }
            let pending = state.pendingHiDPISetups.contains(info.id)
            let active = Services.virtualScreens.hiDPIMirrorHelper(for: info.id) != nil || pending
            let name = Displays.name(info)
            if config.enabled && !active {
                var wanted = config
                // The helper recorded in the snapshot may have been replaced since; use the current one.
                wanted.helperVirtualScreenID = SettingsStore.shared.displaySettings(for: key).hiDPIMirror?.helperVirtualScreenID
                if run.attempt("enable HiDPI on \(name)", { try Services.virtualScreens.enableHiDPIMirror(for: info.id, config: wanted) }) {
                    run.hiDPIRequested.append(info.id)
                    changed = true
                }
            } else if config.enabled && pending {
                run.hiDPIRequested.append(info.id)
            } else if !config.enabled && active {
                Services.virtualScreens.disableHiDPIMirror(for: info.id)
                changed = true
            }
        }
        return changed
    }

    private func applyModes(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.onlineSnapshots {
            guard let info = state.display(key: key) else { continue }
            let name = Displays.name(info)
            if let spec = snap.mode {
                // Snapshots without HiDPI information follow the display's current HiDPI state.
                if snap.hiDPIMirror?.enabled ?? (state.hiDPIMirrors[info.id] != nil) {
                    // With HiDPI mirroring the user-visible mode belongs to the helper screen (once it is set up),
                    // which only offers HiDPI modes.
                    if !spec.hiDPI {
                        Log.info(automationLog, "Preset “\(run.preset.name)”: \(name) uses HiDPI mirroring, so \(spec.label) (not HiDPI) was skipped")
                    } else if let helper = state.hiDPIMirrors[info.id], Displays.isHiDPIActive(info.id),
                       let currentMode = Services.display.currentMode(for: helper), !spec.matches(currentMode) {
                        if run.attempt("set \(spec.label) on \(name)", {
                            try Displays.setHiDPISize(width: spec.width, height: spec.height, refreshRate: spec.refreshRate, for: info.id)
                        }) {
                            changed = true
                        }
                    }
                } else if let currentMode = Services.display.currentMode(for: info.id), !spec.matches(currentMode) {
                    if run.attempt("set \(spec.label) on \(name)", { try Services.display.setMode(matching: spec, for: info.id) }) {
                        changed = true
                    }
                }
            }
            if let rotation = snap.rotation, info.kind != .virtual, info.rotation != rotation {
                if run.attempt("rotate \(name) to \(rotation)°", { try Services.display.setRotation(rotation, for: info.id) }) {
                    changed = true
                }
            }
        }
        return changed
    }

    private func applyMirroring(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.onlineSnapshots {
            guard let info = state.display(key: key) else { continue }
            // HiDPI mirroring owns this display's mirror relationship.
            if snap.hiDPIMirror?.enabled == true { continue }
            let ownHelper = state.hiDPIMirrors[info.id]
            let currentMaster = info.mirrorMaster.flatMap { $0 == ownHelper ? nil : $0 }
            let name = Displays.name(info)
            if let masterKey = snap.mirrorOf {
                guard let master = state.display(key: masterKey) else {
                    Log.info(automationLog, "Preset “\(run.preset.name)”: \(Displays.name(forKey: masterKey)) is not connected; \(name) is not mirrored")
                    continue
                }
                let masterID = Displays.arrangementMember(for: master.id)
                if currentMaster != masterID, masterID != info.id {
                    if run.attempt("mirror \(name) to \(Displays.name(master))", { try Services.display.mirror(info.id, of: masterID) }) {
                        changed = true
                    }
                }
            } else if currentMaster != nil, snap.connected == true {
                // A full snapshot of a display that was not mirroring: restore the extended desktop.
                if run.attempt("stop mirroring \(name)", { try Services.display.mirror(info.id, of: nil) }) {
                    changed = true
                }
            }
        }
        return changed
    }

    private func applyArrangement(_ run: Run) -> Bool {
        let state = AppState.shared
        var origins: [DisplayID: CGPoint] = [:]
        var physicalForMember: [DisplayID: DisplayKey] = [:]
        for (key, snap) in run.onlineSnapshots {
            guard let origin = snap.origin, snap.mirrorOf == nil, let info = state.display(key: key) else { continue }
            let memberID = Displays.arrangementMember(for: info.id)
            guard let member = state.display(memberID), member.mirrorMaster == nil else { continue }
            origins[memberID] = origin.cgPoint
            physicalForMember[memberID] = key
        }
        guard !origins.isEmpty else { return false }

        // Anchor: the preset's main display, otherwise the current main display, stays at (0, 0).
        var anchor: CGPoint?
        if let mainKey = run.preset.mainDisplay, let mainInfo = state.display(key: mainKey) {
            anchor = origins[Displays.arrangementMember(for: mainInfo.id)]
        }
        if anchor == nil, let main = Displays.mainInfo { anchor = origins[main.id] }
        if let anchor, anchor != .zero {
            origins = origins.mapValues { CGPoint(x: $0.x - anchor.x, y: $0.y - anchor.y) }
        }

        let differs = origins.contains { id, target in
            guard let bounds = state.display(id)?.bounds else { return false }
            return abs(bounds.minX - target.x) > 0.5 || abs(bounds.minY - target.y) > 0.5
        }
        guard differs else { return false }
        return run.attempt("arrange displays") { try Services.display.setOrigins(origins) }
    }

    private func applyMainDisplay(_ run: Run) -> Bool {
        let state = AppState.shared
        guard let mainKey = run.preset.mainDisplay, let target = state.display(key: mainKey) else { return false }
        let member = Displays.arrangementMember(for: target.id)
        guard Displays.mainInfo?.id != member, !Displays.isRegularMirror(target) else { return false }
        return run.attempt("make \(Displays.name(target)) the main display") { try Services.display.setMainDisplay(member) }
    }

    private func applyBrightness(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.onlineSnapshots {
            guard let info = state.display(key: key) else { continue }
            // While the backend is still being detected, or a hardware backend's level has not been read or written
            // yet, brightness(for:) is only the saved level (a guess), so the preset's value is always sent.
            if let brightness = snap.brightness, Displays.canControlBrightness(info.id) {
                let control = state.control(info.id)
                let levelUnknown = control.isPending
                    || ((control.backend == .ddc || control.backend == .native) && control.hardwareBrightness == nil)
                if levelUnknown || abs(Services.brightness.brightness(for: info.id) - brightness) > 0.004 {
                    Services.brightness.setBrightness(brightness.clamped(to: 0...1), for: info.id, animated: true)
                    changed = true
                }
            }
            if let contrast = snap.contrast, let currentContrast = state.control(info.id).contrast,
               abs(currentContrast - contrast) > 0.004 {
                Services.brightness.setContrast(contrast.clamped(to: 0...1), for: info.id)
                changed = true
            }
        }
        return changed
    }

    private func applyColor(_ run: Run) -> Bool {
        let state = AppState.shared
        var changed = false
        for (key, snap) in run.onlineSnapshots {
            guard let info = state.display(key: key) else { continue }
            let name = Displays.name(info)
            if let adjustment = snap.colorAdjustment, Services.color.adjustment(for: info.id) != adjustment {
                Services.color.setAdjustment(adjustment, for: info.id)
                SettingsStore.shared.updateDisplay(key) { $0.colorAdjustment = adjustment }
                changed = true
            }
            if let path = snap.colorProfilePath, !ProfilePaths.same(Services.color.currentProfile(for: info.id)?.path, path) {
                run.attempt("color profile on \(name)") {
                    guard let profile = ProfilePaths.profile(atPath: path) else {
                        throw EkranError("The color profile “\(URL(fileURLWithPath: path).lastPathComponent)” is no longer installed.")
                    }
                    try Services.color.setProfile(profile, for: info.id)
                    changed = true
                }
            }
            if let hdr = snap.hdrEnabled, info.supportsHDR, info.isHDREnabled != hdr {
                if run.attempt("turn HDR \(Format.onOff(hdr)) on \(name)", { try Services.display.setHDR(hdr, for: info.id) }) {
                    changed = true
                }
            }
        }
        return changed
    }
}

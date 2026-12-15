import Foundation
import CoreGraphics
import EkranCore

/// Display operations shared by hotkeys, automation rules and commands, plus `perform(HotkeyAction)`.
/// All methods run on the main thread.
final class DisplayActions {
    private unowned let presets: PresetEngine
    private unowned let protection: ConfigurationProtection
    private let registry = SequenceRegistry()
    /// Values we just set (AppState may lag behind rapid key repeats).
    private var contrastCache: [DisplayID: (value: Double, date: Date)] = [:]
    private var muteCache: [DisplayID: (value: Bool, date: Date)] = [:]

    init(presets: PresetEngine, protection: ConfigurationProtection) {
        self.presets = presets
        self.protection = protection
    }

    func stop() {
        registry.cancelAll()
    }

    // MARK: - Hotkey actions

    func perform(_ action: HotkeyAction) {
        MainThread.run { self.performOnMain(action) }
    }

    private func performOnMain(_ action: HotkeyAction) {
        guard Displays.servicesReady else {
            Log.error(automationLog, "Ignoring “\(action.label)”: services are not ready")
            return
        }
        Log.debug(automationLog, "Perform: \(action.label)")
        do {
            switch action {
            case .brightnessUp(let key):
                stepBrightness(+1, on: [try Displays.resolve(key)], quiet: false)
            case .brightnessDown(let key):
                stepBrightness(-1, on: [try Displays.resolve(key)], quiet: false)
            case .brightnessUpAll:
                stepBrightness(+1, on: Displays.independentDisplays.map(\.id), quiet: true)
            case .brightnessDownAll:
                stepBrightness(-1, on: Displays.independentDisplays.map(\.id), quiet: true)
            case .contrastUp(let key):
                stepContrast(+1, on: try Displays.resolve(key))
            case .contrastDown(let key):
                stepContrast(-1, on: try Displays.resolve(key))
            case .volumeUp(let key):
                stepVolume(+1, on: try Displays.resolve(key))
            case .volumeDown(let key):
                stepVolume(-1, on: try Displays.resolve(key))
            case .toggleMute(let key):
                let id = try Displays.resolve(key)
                if try toggleMute(id) {
                    OSD.level(.muted, 0, on: id)
                } else {
                    OSD.level(.volume, AppState.shared.control(id).volume ?? 0, on: id)
                }
            case .toggleXDR(let key):
                let id = try Displays.resolve(key)
                if try toggleXDR(id) {
                    OSD.level(.xdr, 1, on: id)
                } else {
                    OSD.level(.brightness, Services.brightness.brightness(for: id), on: id)
                }
            case .toggleHDR(let key):
                let id = try Displays.resolve(key)
                let enabled = try toggleHDR(id)
                OSD.textAfterReconfiguration(enabled ? "HDR on" : "HDR off", symbol: "sparkles", on: id)
            case .togglePIP(let key):
                let id = try Displays.resolve(key)
                switch togglePIP(id) {
                case .started:
                    break
                case .stopped:
                    OSD.text("Picture in Picture stopped", symbol: "pip.exit", on: id)
                case .failed:
                    // The stream service has reported why.
                    OSD.text("Picture in Picture could not start", symbol: "exclamationmark.triangle", on: id)
                }
            case .toggleVirtualScreen(let configID):
                let result = try toggleVirtualScreen(configID)
                OSD.textAfterReconfiguration("“\(result.config.name)” \(result.connected ? "connected" : "disconnected")",
                                             symbol: "rectangle.dashed", on: DisplayGeometry.displayUnderMouse())
            case .toggleHiDPIMirror(let key):
                let id = try Displays.resolve(key)
                if try toggleHiDPI(id) {
                    confirmHiDPIWhenReady(id)
                } else {
                    OSD.textAfterReconfiguration("HiDPI off", symbol: "textformat.size", on: id)
                }
            case .nextResolution(let key):
                try cycleResolution(+1, key: key)
            case .previousResolution(let key):
                try cycleResolution(-1, key: key)
            case .applyPreset(let presetID):
                presets.apply(presetID)
            case .disconnectDisplay(let key):
                let id = try Displays.resolve(key)
                let name = try disconnect(id)
                OSD.textAfterReconfiguration("Disconnected \(name)", symbol: "display.trianglebadge.exclamationmark", on: nil)
            case .reconnectAllDisplays:
                let count = AppState.shared.disconnectedDisplays.count
                Services.display.reconnectAll()
                OSD.text(count == 0 ? "No disconnected displays" : "Reconnecting \(count) display\(count == 1 ? "" : "s")",
                         symbol: "display.2", on: nil)
            case .toggleBlackout(let key):
                let id = try Displays.resolve(key)
                let name = Displays.name(id)
                if try toggleBlackout(id) {
                    // Tell the user on another (visible) display how to undo it.
                    if let other = Displays.otherVisibleDisplay(than: id) {
                        OSD.text("\(name) blacked out", symbol: "moon.fill", on: other)
                    }
                } else {
                    OSD.text("Blackout off", symbol: "display", on: id)
                }
            case .setMainDisplay(let key):
                let id = try Displays.resolve(key)
                try setMain(id)
                OSD.textAfterReconfiguration("Main display", symbol: "menubar.rectangle", on: id)
            case .rotate(let key):
                let id = try Displays.resolve(key)
                let degrees = try rotate(id, to: nil)
                OSD.textAfterReconfiguration("Rotated to \(degrees)°", symbol: "rotate.right", on: id)
            case .identifyDisplays:
                Services.display.identifyDisplays(duration: 3)
            case .openMenu:
                Services.ui?.showMenu()
            case .openSettings:
                Services.ui?.openSettings(tab: nil, display: nil)
            case .setInputSource(let key, let value):
                let id = try Displays.resolve(key)
                let name = try setInputSource(value, for: id)
                OSD.text("Input: \(name)", symbol: "cable.connector", on: id)
            case .setPowerMode(let key, let mode):
                let id = try Displays.resolve(key)
                try setPowerMode(mode, for: id)
                let text = "\(Displays.name(id)): \(mode.name)"
                if mode == .on {
                    OSD.text(text, symbol: "power", on: id)
                } else if let other = Displays.otherVisibleDisplay(than: id) {
                    // The display itself is going dark.
                    OSD.text(text, symbol: "power", on: other)
                }
            case .setResolution(let key, let spec):
                let id = try Displays.resolve(key)
                switch try setResolution(spec, for: id) {
                case .applied:
                    OSD.textAfterReconfiguration(spec.label, symbol: "display", on: id)
                case .unchanged:
                    OSD.text(spec.label, symbol: "display", on: id)
                case .rebuildingHiDPI:
                    OSD.text("Switching to \(spec.width) × \(spec.height)…", symbol: "textformat.size", on: id)
                }
            case .stopMirroring:
                let mirrors = AppState.shared.displays.filter { Displays.isRegularMirror($0) }
                if mirrors.isEmpty {
                    OSD.text("No display is mirroring", symbol: "rectangle.on.rectangle.slash", on: nil)
                } else {
                    try Services.display.stopAllMirroring()
                    protection.noteUserChange()
                    OSD.textAfterReconfiguration("Mirroring stopped", symbol: "rectangle.on.rectangle.slash", on: nil)
                }
            case .stopAllStreams:
                let count = AppState.shared.streamSessions.count
                Services.stream.stopAll()
                OSD.text(count == 0 ? "No Picture in Picture or stream is running"
                                    : "Closed \(count) Picture in Picture window\(count == 1 ? "" : "s") and streams",
                         symbol: "pip.exit", on: nil)
            case .restoreSystemColors:
                Services.color.restoreSystemColors()
                OSD.text("System colors restored", symbol: "paintpalette", on: nil)
            case .toggleProtection:
                let enabled = !SettingsStore.shared.settings.protection.enabled
                SettingsStore.shared.update { $0.protection.enabled = enabled }
                OSD.text("Configuration protection \(enabled ? "on" : "off")",
                         symbol: enabled ? "lock.shield" : "lock.open", on: nil)
            }
        } catch {
            AppState.shared.report(error, context: action.label)
        }
    }

    // MARK: - Brightness / contrast / volume steps (with OSD)

    private func stepBrightness(_ direction: Int, on ids: [DisplayID], quiet: Bool) {
        for id in ids {
            // canControlBrightness also covers a monitor whose DDC support is still being detected (it can be set).
            guard Displays.canControlBrightness(id) else {
                if !quiet {
                    OSD.text("Brightness can't be changed on \(Displays.name(id))", symbol: OSDKind.brightness.symbolName, on: id)
                }
                continue
            }
            let level = Services.brightness.step(direction, fine: false, for: id)
            if level > 1 {
                OSD.level(.xdr, level - 1, on: id)
            } else {
                OSD.level(.brightness, level, on: id)
            }
        }
    }

    private func stepContrast(_ direction: Int, on id: DisplayID) {
        var base = AppState.shared.control(id).contrast
        if let cached = contrastCache[id], Date().timeIntervalSince(cached.date) < 2 { base = cached.value }
        guard let current = base else {
            OSD.text("Contrast not supported", symbol: OSDKind.contrast.symbolName, on: id)
            return
        }
        let value = (((current * 16).rounded() + Double(direction)).clamped(to: 0...16)) / 16
        Services.brightness.setContrast(value, for: id)
        contrastCache[id] = (value, Date())
        OSD.level(.contrast, value, on: id)
    }

    private func stepVolume(_ direction: Int, on id: DisplayID) {
        guard let volume = Services.brightness.stepVolume(direction, fine: false, for: id) else {
            OSD.text("Volume not supported", symbol: "speaker.slash", on: id)
            return
        }
        muteCache[id] = nil
        OSD.level(.volume, volume, on: id)
    }

    /// HiDPI mirroring is set up asynchronously: confirms it on screen once the display shows its helper
    /// (setup failures are reported by the virtual screen service).
    private func confirmHiDPIWhenReady(_ id: DisplayID) {
        let sequence = ActionSequence(name: "Confirm HiDPI on \(Displays.name(id))")
        sequence.waitUntil("wait for HiDPI mirroring", timeout: 10) { Displays.hiDPISetupSettled(id) }
            .then("confirm") {
                if Displays.isHiDPIActive(id) {
                    OSD.text("HiDPI on", symbol: "textformat.size", on: id)
                }
                return 0
            }
        registry.run(sequence)
    }

    private func cycleResolution(_ direction: Int, key: DisplayKey?) throws {
        let id = try Displays.resolve(key)
        if let mode = try stepResolution(id, direction: direction) {
            OSD.textAfterReconfiguration(Format.mode(mode), symbol: "display", on: id)
        } else {
            OSD.text(direction > 0 ? "Largest resolution" : "Smallest resolution", symbol: "display", on: id)
        }
    }

    // MARK: - Shared operations (throw user-facing errors)

    /// Returns true when the display is now muted.
    func toggleMute(_ id: DisplayID) throws -> Bool {
        let control = AppState.shared.control(id)
        guard control.isMuted != nil || control.volume != nil else {
            throw EkranError("\(Displays.name(id)) does not support audio control over DDC.")
        }
        var muted = control.isMuted ?? false
        if let cached = muteCache[id], control.isMuted == nil || Date().timeIntervalSince(cached.date) < 3 {
            muted = cached.value
        }
        Services.brightness.setMuted(!muted, for: id)
        muteCache[id] = (!muted, Date())
        return !muted
    }

    func setMuted(_ muted: Bool, for id: DisplayID) throws {
        let control = AppState.shared.control(id)
        guard control.isMuted != nil || control.volume != nil else {
            throw EkranError("\(Displays.name(id)) does not support audio control over DDC.")
        }
        Services.brightness.setMuted(muted, for: id)
        muteCache[id] = (muted, Date())
    }

    func isMuted(_ id: DisplayID) -> Bool? {
        if let cached = muteCache[id], Date().timeIntervalSince(cached.date) < 3 { return cached.value }
        return AppState.shared.control(id).isMuted
    }

    /// Switches the DDC input source. Returns the input's name (the user's name for it when set).
    @discardableResult
    func setInputSource(_ value: UInt16, for id: DisplayID) throws -> String {
        let info = try Displays.info(id)
        try Displays.requireDDC(id, "its input can't be switched")
        Services.brightness.setInputSource(value, for: id)
        return InputNames.name(for: value, key: info.key)
    }

    func setPowerMode(_ mode: DDCPowerMode, for id: DisplayID) throws {
        _ = try Displays.info(id)
        try Displays.requireDDC(id, "its power mode can't be changed")
        Services.brightness.setPowerMode(mode, for: id)
    }

    /// Maximum XDR boost for a display (1 = unsupported).
    func maxXDRBoost(_ id: DisplayID) -> Double {
        max(Services.color.maxXDRBoost(for: id), AppState.shared.control(id).maxXDRBoost)
    }

    /// Returns true when XDR brightness is now on.
    func toggleXDR(_ id: DisplayID) throws -> Bool {
        let info = try Displays.info(id)
        let name = Displays.name(info)
        guard SettingsStore.shared.displaySettings(for: info.key).xdrAllowed else {
            throw EkranError("XDR brightness is turned off for \(name) in Ekran's display settings.")
        }
        let maxBoost = maxXDRBoost(id)
        guard maxBoost > 1.01 else { throw EkranError("\(name) does not support XDR brightness.") }
        if Services.color.xdrBoost(for: id) > 1.01 {
            Services.brightness.setXDRBoost(1, for: id)
            return false
        }
        Services.brightness.setXDRBoost(maxBoost, for: id)
        return true
    }

    /// Returns true when HDR is now on.
    func toggleHDR(_ id: DisplayID) throws -> Bool {
        let info = try Displays.info(id)
        guard info.supportsHDR else { throw EkranError("\(Displays.name(info)) does not support HDR.") }
        let enable = !info.isHDREnabled
        try Services.display.setHDR(enable, for: id)
        return enable
    }

    /// Returns true when HiDPI mirroring is now on.
    func toggleHiDPI(_ id: DisplayID) throws -> Bool {
        _ = try Displays.info(id)
        if Services.virtualScreens.hiDPIMirrorHelper(for: id) != nil
            || AppState.shared.pendingHiDPISetups.contains(id) {
            Services.virtualScreens.disableHiDPIMirror(for: id)
            return false
        }
        try enableHiDPI(id, width: nil, height: nil)
        return true
    }

    /// Enables HiDPI mirroring with the saved configuration (optionally a specific "looks like" size).
    func enableHiDPI(_ id: DisplayID, width: Int?, height: Int?) throws {
        let info = try Displays.info(id)
        guard info.kind != .virtual else { throw EkranError("HiDPI mirroring is not available for virtual screens.") }
        guard Services.virtualScreens.isSupported else {
            throw EkranError("Virtual screens are not supported on this Mac, so HiDPI mirroring is unavailable.")
        }
        var config = SettingsStore.shared.displaySettings(for: info.key).hiDPIMirror
        config?.enabled = true
        if let width, let height {
            var custom = config ?? HiDPIMirrorConfig()
            custom.enabled = true
            custom.width = width
            custom.height = height
            config = custom
        }
        try Services.virtualScreens.enableHiDPIMirror(for: id, config: config)
    }

    /// What the stream service did, not a guess from the state before the call: a PIP that is still starting counts
    /// as live, so it is stopped rather than doubled.
    @discardableResult
    func togglePIP(_ id: DisplayID) -> PIPToggleOutcome {
        Services.stream.togglePIP(source: Displays.contentSource(for: id))
    }

    /// Returns true when blackout is now on. Throws when the blackout is refused (it would leave no visible display,
    /// or the display is not available), so callers never report a state the display is not in.
    func toggleBlackout(_ id: DisplayID) throws -> Bool {
        let name = Displays.name(id)
        let enable = !Services.color.isBlackedOut(id)
        if enable, let reason = Services.color.blackoutBlockReason(for: id) {
            throw EkranError(reason)
        }
        Services.color.setBlackout(enable, for: id)
        let now = Services.color.isBlackedOut(id)
        guard now == enable else {
            throw EkranError(enable ? "Could not black out \(name)." : "Could not turn the blackout of \(name) off.")
        }
        return now
    }

    func toggleVirtualScreen(_ configID: UUID) throws -> (config: VirtualScreenConfig, connected: Bool) {
        guard let config = SettingsStore.shared.settings.virtualScreens.first(where: { $0.id == configID }) else {
            throw EkranError("This virtual screen no longer exists.")
        }
        if Services.virtualScreens.isConnected(configID) {
            Services.virtualScreens.disconnect(configID)
            return (config, false)
        }
        guard Services.virtualScreens.isSupported else { throw EkranError("Virtual screens are not supported on this Mac.") }
        _ = try Services.virtualScreens.connect(configID)
        return (config, true)
    }

    /// Soft-disconnects a display. The shared rule (AppState.disconnectBlockReason) is checked before anything
    /// happens; the display service tears HiDPI mirroring down itself (and brings it back on reconnect) and routes
    /// Ekran's own virtual screens to the virtual screen service. Returns the display's name.
    @discardableResult
    func disconnect(_ id: DisplayID) throws -> String {
        let info = try Displays.info(id)
        let name = Displays.name(info)
        if let reason = AppState.shared.disconnectBlockReason(for: id) {
            throw EkranError(reason)
        }
        try Services.display.disconnect(id)
        return name
    }

    func setMain(_ id: DisplayID) throws {
        let info = try Displays.info(id)
        guard !Displays.isRegularMirror(info) else {
            throw EkranError("\(Displays.name(info)) is mirroring another display. Stop mirroring first.")
        }
        try Services.display.setMainDisplay(Displays.arrangementMember(for: id))
        protection.noteUserChange()
    }

    /// Rotates to `degrees` (nil = +90°). Returns the new rotation.
    func rotate(_ id: DisplayID, to degrees: Int?) throws -> Int {
        let info = try Displays.info(id)
        guard info.kind != .virtual else { throw EkranError("Virtual screens can't be rotated.") }
        let target = degrees ?? (info.rotation + 90) % 360
        if target == info.rotation { return target }
        try Services.display.setRotation(target, for: id)
        return target
    }

    /// Switches to the next larger/smaller resolution. Returns nil at the end of the list. Risky modes are applied
    /// tentatively by the display service (default confirmation).
    func stepResolution(_ id: DisplayID, direction: Int) throws -> DisplayMode? {
        let target = AppState.shared.modeTarget(for: id)
        guard let current = Services.display.currentMode(for: target) else {
            throw EkranError("The current resolution of \(Displays.name(id)) is unknown.")
        }
        let includeHidden = SettingsStore.shared.settings.general.showHiddenModes
        let modes = Services.display.modes(for: target, includeHidden: includeHidden)
        guard let next = ModeTools.step(from: current, direction: direction, modes: modes, includeHidden: includeHidden) else {
            return nil
        }
        try Services.display.setMode(next, for: target)
        return next
    }

    enum ResolutionOutcome {
        case applied
        case unchanged
        /// HiDPI mirroring: the helper screen is switched or rebuilt for the new "looks like" size (asynchronously).
        case rebuildingHiDPI
    }

    /// Applies `spec` to what the user sees on `id` (AppState.modeTarget): the display itself, or its HiDPI helper
    /// while HiDPI mirroring is active. Default confirmation: risky modes are applied tentatively.
    @discardableResult
    func setResolution(_ spec: DisplayModeSpec, for id: DisplayID) throws -> ResolutionOutcome {
        let info = try Displays.info(id)
        let target = AppState.shared.modeTarget(for: id)
        if let current = Services.display.currentMode(for: target), spec.matches(current) { return .unchanged }
        guard target != id else {
            try Services.display.setMode(matching: spec, for: id)
            return .applied
        }
        // HiDPI mirroring: select the helper's mode when it has one, otherwise have the helper rebuilt for the new
        // "looks like" size (HiDPI sizes only).
        if spec.bestMatch(in: Services.display.modes(for: target, includeHidden: true)) != nil {
            try Services.display.setMode(matching: spec, for: target)
            return .applied
        }
        guard spec.hiDPI else {
            throw EkranError("\(Displays.name(info)) uses HiDPI mirroring, which only offers HiDPI resolutions. Turn HiDPI off to use \(spec.label).")
        }
        let selected = try Displays.setHiDPISize(width: spec.width, height: spec.height, refreshRate: spec.refreshRate, for: id)
        return selected ? .applied : .rebuildingHiDPI
    }
}

extension OSD {
    /// Shows text once a display reconfiguration had time to finish (OSD windows move with the change).
    static func textAfterReconfiguration(_ text: String, symbol: String?, on id: DisplayID?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let target = id.flatMap { AppState.shared.display($0) != nil ? $0 : nil }
            OSD.text(text, symbol: symbol, on: target)
        }
    }
}

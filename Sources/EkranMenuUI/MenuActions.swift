import AppKit
import EkranCore

/// Every command the popover sends goes through here: services are resolved defensively (the view must
/// never crash before registration), meaningful actions are logged and failures surface as error toasts
/// through `AppState.report` (cancellations are only logged). All functions are called on the main thread
/// (SwiftUI actions).
enum MenuActions {
    static let logCategory = "menu"

    // MARK: Plumbing

    /// Runs `body`, reporting any thrown error with `context` as the toast prefix.
    static func attempt(_ context: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            report(error, context: context)
        }
    }

    /// Error toast, except for cancellations (e.g. a dismissed password prompt), which are only logged.
    static func report(_ error: Error, context: String) {
        if let ekranError = error as? EkranError, ekranError.isCancellation {
            Log.info(logCategory, "\(context): cancelled by the user")
            return
        }
        AppState.shared.report(error, context: context)
    }

    /// Unwraps a (possibly unregistered) service or throws a user-facing error.
    static func require<Service>(_ service: Service?, _ feature: String) throws -> Service {
        guard let service else {
            throw EkranError("\(feature) is not ready yet. Please try again in a moment.")
        }
        return service
    }

    private static func name(_ info: DisplayInfo) -> String { AppState.shared.displayName(info) }

    // MARK: App

    static func identifyDisplays() {
        attempt("Could not identify displays") {
            try require(Services.display, "Display control").identifyDisplays(duration: 3)
        }
    }

    static func openSettings(tab: SettingsTab? = nil, display: DisplayKey? = nil) {
        guard let ui = Services.ui else {
            Log.error(logCategory, "Settings requested before the UI router was registered")
            return
        }
        ui.openSettings(tab: tab, display: display)
    }

    static func quit() {
        Log.info(logCategory, "Quit requested from the menu")
        if let ui = Services.ui {
            ui.quit()
        } else {
            NSApp.terminate(nil)
        }
    }

    // MARK: Arrangement & mirroring

    static func setMainDisplay(_ info: DisplayInfo) {
        attempt("Could not make \(name(info)) the main display") {
            let service = try require(Services.display, "Display control")
            // While HiDPI mirroring is active the panel mirrors its helper screen, and the helper owns the
            // arrangement position and the main role.
            let target = AppState.shared.arrangementTarget(for: info.id)
            let via = target == info.id ? "" : " through its HiDPI helper [\(target)]"
            Log.info(logCategory, "Set main display: \(info.name) [\(info.id)]\(via)")
            try service.setMainDisplay(target)
        }
    }

    static func mirror(_ info: DisplayInfo, of master: DisplayInfo) {
        attempt("Could not mirror \(name(info))") {
            let service = try require(Services.display, "Display control")
            // A display in HiDPI mode is itself a mirror of its helper screen: join that mirror set.
            let masterID = AppState.shared.modeTarget(for: master.id)
            Log.info(logCategory, "Mirror \(info.name) [\(info.id)] of \(master.name) [\(masterID)]")
            try service.mirror(info.id, of: masterID)
        }
    }

    static func stopMirroring(_ info: DisplayInfo) {
        attempt("Could not stop mirroring \(name(info))") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Stop mirroring \(info.name) [\(info.id)]")
            try service.mirror(info.id, of: nil)
        }
    }

    static func stopAllMirroring() {
        attempt("Could not stop mirroring") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Stop all mirroring")
            try service.stopAllMirroring()
        }
    }

    static func setRotation(_ degrees: Int, for info: DisplayInfo) {
        guard degrees != info.rotation else { return }
        attempt("Could not rotate \(name(info))") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Rotate \(info.name) [\(info.id)] to \(degrees)°")
            try service.setRotation(degrees, for: info.id)
        }
    }

    // MARK: Modes

    /// Returns false when the switch failed (the error has been reported).
    ///
    /// Uses the default `.automatic` confirmation: the display service applies risky modes (hidden, or not
    /// usable for the desktop) tentatively, shows its own "Keep this resolution?" panel and reverts on its own
    /// unless the change is kept (the display card shows the same prompt, see PendingModeBanner).
    @discardableResult
    static func setMode(_ mode: DisplayMode, target: DisplayID, for info: DisplayInfo) -> Bool {
        var succeeded = false
        attempt("Could not switch \(name(info)) to \(mode.resolutionLabel)") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Set mode \(mode.resolutionKey) @ \(mode.refreshLabel) (#\(mode.modeID)) on \(target) for \(info.name)")
            try service.setMode(mode, for: target)
            succeeded = true
        }
        MenuDataCache.shared.invalidate(target)
        return succeeded
    }

    /// Keeps a tentatively applied mode (the display service saves it permanently).
    static func confirmPendingMode(_ change: PendingModeChange) {
        attempt("Could not keep \(change.applied.label)") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Keep tentative mode \(change.applied.label) on [\(change.displayID)]")
            service.confirmPendingMode(for: change.displayID)
        }
        MenuDataCache.shared.invalidate(change.displayID)
    }

    /// Reverts a tentatively applied mode now instead of waiting for the countdown.
    static func revertPendingMode(_ change: PendingModeChange) {
        attempt("Could not revert \(change.applied.label)") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Revert tentative mode \(change.applied.label) on [\(change.displayID)]")
            service.revertPendingMode(for: change.displayID)
        }
        MenuDataCache.shared.invalidate(change.displayID)
    }

    static func toggleFavorite(_ resolutionKey: String, for key: DisplayKey) {
        SettingsStore.shared.updateDisplay(key) { settings in
            if let index = settings.favoriteResolutions.firstIndex(of: resolutionKey) {
                settings.favoriteResolutions.remove(at: index)
            } else {
                settings.favoriteResolutions.append(resolutionKey)
            }
        }
    }

    // MARK: HDR, presets, HiDPI, XDR, blackout

    static func setHDR(_ enabled: Bool, for info: DisplayInfo) {
        attempt(enabled ? "Could not turn on HDR" : "Could not turn off HDR") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "HDR \(enabled ? "on" : "off") for \(info.name) [\(info.id)]")
            try service.setHDR(enabled, for: info.id)
        }
    }

    static func activatePreset(_ preset: DisplayPresetInfo, for info: DisplayInfo) {
        attempt("Could not activate the “\(preset.name)” preset") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Activate reference preset \(preset.name) (#\(preset.id)) on \(info.name)")
            try service.activatePreset(preset.id, for: info.id)
        }
        MenuDataCache.shared.invalidate(info.id)
    }

    static func setHiDPI(_ enabled: Bool, for info: DisplayInfo) {
        attempt(enabled ? "Could not enable HiDPI on \(name(info))" : "Could not disable HiDPI on \(name(info))") {
            let service = try require(Services.virtualScreens, "Virtual screens")
            Log.info(logCategory, "HiDPI mirror \(enabled ? "on" : "off") for \(info.name) [\(info.id)]")
            if enabled {
                var config = SettingsStore.shared.displaySettings(for: info.key).hiDPIMirror
                config?.enabled = true
                try service.enableHiDPIMirror(for: info.id, config: config)
            } else {
                service.disableHiDPIMirror(for: info.id)
            }
        }
        MenuDataCache.shared.invalidateAll()
    }

    static func setXDR(_ enabled: Bool, for info: DisplayInfo, maxBoost: Double) {
        attempt("Could not change XDR brightness") {
            let service = try require(Services.brightness, "Brightness control")
            let factor = enabled ? max(1, maxBoost) : 1
            Log.info(logCategory, "XDR boost \(String(format: "%.2f", factor))× for \(info.name) [\(info.id)]")
            service.setXDRBoost(factor, for: info.id)
        }
    }

    static func setBlackout(_ enabled: Bool, for info: DisplayInfo) {
        attempt("Could not change blackout") {
            let service = try require(Services.color, "Color control")
            Log.info(logCategory, "Blackout \(enabled ? "on" : "off") for \(info.name) [\(info.id)]")
            service.setBlackout(enabled, for: info.id)
        }
    }

    // MARK: Brightness & DDC

    /// Brightness slider write. `unified` = the slider spans the XDR range (setLevel), otherwise plain
    /// combined brightness that leaves an active XDR boost untouched.
    static func writeBrightness(_ value: Double, for id: DisplayID, unified: Bool) {
        guard let service = Services.brightness else { return }
        if unified {
            service.setLevel(value, for: id, animated: false)
        } else {
            service.setBrightness(value, for: id, animated: false)
        }
    }

    /// "All displays" slider write: the same combined brightness (no XDR) on every display in `ids`.
    static func writeBrightness(_ value: Double, for ids: [DisplayID]) {
        guard let service = Services.brightness else { return }
        for id in ids {
            service.setBrightness(value, for: id, animated: false)
        }
    }

    static func writeContrast(_ value: Double, for id: DisplayID) {
        Services.brightness?.setContrast(value, for: id)
    }

    static func writeVolume(_ value: Double, for id: DisplayID) {
        Services.brightness?.setVolume(value, for: id)
    }

    static func setMuted(_ muted: Bool, for info: DisplayInfo) {
        attempt("Could not change mute") {
            let service = try require(Services.brightness, "Brightness control")
            Log.info(logCategory, "\(muted ? "Mute" : "Unmute") \(info.name) [\(info.id)]")
            service.setMuted(muted, for: info.id)
        }
    }

    static func setInputSource(_ value: UInt16, name inputName: String, for info: DisplayInfo) {
        attempt("Could not switch the input of \(name(info))") {
            let service = try require(Services.brightness, "Brightness control")
            Log.info(logCategory, "Switch input of \(info.name) [\(info.id)] to \(inputName) (0x\(String(value, radix: 16)))")
            service.setInputSource(value, for: info.id)
        }
    }

    // MARK: Connect / disconnect

    /// The display service routes every case itself: Ekran's own virtual screens are disconnected through the
    /// virtual screen service, a HiDPI-mirrored panel has its helper torn down first (HiDPI returns after
    /// reconnecting), and AppState.disconnectBlockReason(for:) is enforced.
    static func disconnect(_ info: DisplayInfo) {
        attempt("Could not disconnect \(name(info))") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Disconnect \(info.name) [\(info.id)]")
            try service.disconnect(info.id)
        }
    }

    static func reconnect(_ display: DisconnectedDisplay) {
        attempt("Could not reconnect \(display.name)") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Reconnect \(display.name) [\(display.id)]")
            try service.reconnect(display.id)
        }
    }

    static func reconnectAll() {
        attempt("Could not reconnect displays") {
            let service = try require(Services.display, "Display control")
            Log.info(logCategory, "Reconnect all displays")
            service.reconnectAll()
        }
    }

    static func setHiddenInMenu(_ hidden: Bool, key: DisplayKey) {
        SettingsStore.shared.updateDisplay(key) { $0.hiddenInMenu = hidden }
    }

    static func showAllHiddenDisplays() {
        SettingsStore.shared.update { settings in
            for key in settings.displays.keys where settings.displays[key]?.hiddenInMenu == true {
                settings.displays[key]?.hiddenInMenu = false
            }
        }
    }

    // MARK: Picture in Picture & streaming

    static func togglePIP(_ info: DisplayInfo) {
        attempt("Could not toggle Picture in Picture") {
            let service = try require(Services.stream, "Picture in Picture")
            let outcome = service.togglePIP(source: info.id)
            Log.info(logCategory, "Toggle PIP for \(info.name) [\(info.id)]: \(outcome.rawValue)")
        }
    }

    static func startPIP(_ info: DisplayInfo) {
        attempt("Could not start Picture in Picture") {
            let service = try require(Services.stream, "Picture in Picture")
            Log.info(logCategory, "Start PIP for \(info.name) [\(info.id)]")
            service.startPIP(source: info.id, options: nil)
        }
    }

    /// Lets the user pick a window with the system picker and opens a PIP of it. The popover closes first so
    /// the windows to choose from are not covered.
    static func pickWindowForPIP() {
        attempt("Could not start Picture in Picture") {
            let service = try require(Services.stream, "Picture in Picture")
            Log.info(logCategory, "Pick a window for PIP")
            Services.ui?.closeMenu()
            service.pickWindowForPIP(options: nil)
        }
    }

    static func startStream(source: DisplayInfo, target: DisplayInfo) {
        attempt("Could not start streaming") {
            let service = try require(Services.stream, "Streaming")
            Log.info(logCategory, "Stream \(source.name) [\(source.id)] to \(target.name) [\(target.id)]")
            service.startStream(source: source.id, target: target.id, options: nil)
        }
    }

    static func setClickThrough(_ enabled: Bool, for session: StreamSessionInfo) {
        updateOptions(of: session, "click-through \(enabled ? "on" : "off")") { $0.clickThrough = enabled }
    }

    static func setAlwaysOnTop(_ enabled: Bool, for session: StreamSessionInfo) {
        updateOptions(of: session, "always on top \(enabled ? "on" : "off")") { $0.alwaysOnTop = enabled }
    }

    static func setOpacity(_ opacity: Double, for session: StreamSessionInfo) {
        updateOptions(of: session, "opacity \(MenuFormat.percent(opacity))") { $0.opacity = opacity }
    }

    /// Changes options of a running session live. Starts from the session's latest published options, so
    /// changes made meanwhile elsewhere (the PIP window's own menu, Settings) are kept.
    private static func updateOptions(of session: StreamSessionInfo, _ summary: String, _ change: (inout PIPOptions) -> Void) {
        attempt("Could not change the Picture in Picture window") {
            let service = try require(Services.stream, "Picture in Picture")
            var options = AppState.shared.streamSessions.first(where: { $0.id == session.id })?.options ?? session.options
            let before = options
            change(&options)
            guard options != before else { return }
            Log.info(logCategory, "Session \(session.id): \(summary)")
            service.updateOptions(options, for: session.id)
        }
    }

    static func stopSession(_ id: UUID) {
        attempt("Could not stop the stream") {
            let service = try require(Services.stream, "Picture in Picture")
            Log.info(logCategory, "Stop stream session \(id)")
            service.stop(id)
        }
    }

    static func stopAllSessions() {
        attempt("Could not stop streams") {
            let service = try require(Services.stream, "Picture in Picture")
            Log.info(logCategory, "Stop all stream sessions")
            service.stopAll()
        }
    }

    static func requestScreenRecording() {
        Services.stream?.requestScreenCapturePermission()
    }

    static func requestAccessibility() {
        Services.keyboard?.requestAccessibility()
    }

    // MARK: Virtual screens

    static func setVirtualScreen(_ config: VirtualScreenConfig, connected: Bool) {
        attempt(connected ? "Could not connect “\(config.name)”" : "Could not disconnect “\(config.name)”") {
            let service = try require(Services.virtualScreens, "Virtual screens")
            Log.info(logCategory, "\(connected ? "Connect" : "Disconnect") virtual screen \(config.name) (\(config.id))")
            if connected {
                try service.connect(config.id)
            } else {
                service.disconnect(config.id)
            }
        }
    }

    /// Adds a copy of `template` with a fresh identity (UUID, serial, unique name) and connects it.
    static func addVirtualScreen(from template: VirtualScreenConfig) {
        attempt("Could not create the virtual screen") {
            let service = try require(Services.virtualScreens, "Virtual screens")
            guard service.isSupported else { throw EkranError("Virtual screens are not supported on this Mac.") }
            var config = template
            config.id = UUID()
            config.serialNumber = UInt32.random(in: 0x1000...0xFFFF_FFF0)
            config.name = uniqueVirtualScreenName(base: template.name)
            config.isHiDPIMirrorHelper = false
            config.helperForDisplay = nil
            config.connectOnLaunch = false
            let added = service.add(config)
            Log.info(logCategory, "Created virtual screen \(added.name) (\(added.id)) from template \(template.name)")
            try service.connect(added.id)
        }
    }

    private static func uniqueVirtualScreenName(base: String) -> String {
        let existing = Set(SettingsStore.shared.settings.virtualScreens.map(\.name))
        guard existing.contains(base) else { return base }
        var index = 2
        while existing.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    // MARK: Sidecar

    static func setSidecar(_ device: SidecarDeviceInfo, connected: Bool, completion: @escaping () -> Void) {
        guard let service = Services.display else {
            AppState.shared.report(EkranError("Display control is not ready yet. Please try again in a moment."),
                                   context: "Could not reach \(device.name)")
            completion()
            return
        }
        Log.info(logCategory, "\(connected ? "Connect" : "Disconnect") Sidecar device \(device.name) (\(device.id))")
        let handler: (Error?) -> Void = { error in
            MainThread.run {
                completion()
                if let error {
                    report(error, context: connected ? "Could not connect \(device.name)" : "Could not disconnect \(device.name)")
                }
                Services.display?.refreshSidecarDevices()
            }
        }
        if connected {
            service.connectSidecar(device.id, completion: handler)
        } else {
            service.disconnectSidecar(device.id, completion: handler)
        }
    }

    // MARK: Presets

    static func applyPreset(_ preset: ConfigurationPreset) {
        attempt("Could not apply “\(preset.name)”") {
            let service = try require(Services.automation, "Presets")
            Log.info(logCategory, "Apply preset \(preset.name) (\(preset.id))")
            service.applyPreset(preset.id)
        }
    }

    /// Saves the current configuration; an empty name falls back to "Preset N".
    @discardableResult
    static func savePreset(named rawName: String) -> ConfigurationPreset? {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = defaultPresetName() }
        guard let service = Services.automation else {
            AppState.shared.report(EkranError("Presets are not ready yet. Please try again in a moment."), context: "Could not save the preset")
            return nil
        }
        let preset = service.saveCurrentConfiguration(name: name)
        Log.info(logCategory, "Saved preset \(preset.name) (\(preset.id))")
        AppState.shared.notify("Saved preset “\(preset.name)”.")
        return preset
    }

    static func deletePreset(_ preset: ConfigurationPreset) {
        attempt("Could not delete “\(preset.name)”") {
            let service = try require(Services.automation, "Presets")
            Log.info(logCategory, "Delete preset \(preset.name) (\(preset.id))")
            service.deletePreset(preset.id)
        }
    }

    static func defaultPresetName() -> String {
        let existing = Set(SettingsStore.shared.settings.presets.map(\.name))
        var index = SettingsStore.shared.settings.presets.count + 1
        while existing.contains("Preset \(index)") { index += 1 }
        return "Preset \(index)"
    }
}

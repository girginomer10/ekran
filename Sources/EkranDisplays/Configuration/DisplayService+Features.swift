import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

extension DisplayService {
    // MARK: - HDR

    /// The System Settings "High Dynamic Range" switch (MonitorPanel), falling back to SkyLight.
    /// The result is verified after ~1 s (MonitorPanel's setter does not report failures).
    public func setHDR(_ enabled: Bool, for id: DisplayID) throws {
        let label = displayLabel(id)
        guard Self.isOnline(id) else { throw EkranError("\(label) is not connected.") }
        let monitorPanel = isKnownToMonitorPanel(id)
        let state: (supported: Bool, enabled: Bool) = MainThread.sync {
            let panelSupports = monitorPanel && EKMPHasHDRModes(id)
            let panelEnabled = monitorPanel && EKMPPrefersHDRModes(id)
            return (panelSupports || EKSLSDisplaySupportsHDR(id), panelEnabled || EKSLSDisplayIsHDREnabled(id))
        }
        guard state.supported else { throw EkranError("\(label) does not support HDR.") }

        if state.enabled != enabled {
            let viaMonitorPanel: Bool = monitorPanel && MainThread.sync { EKMPSetPrefersHDRModes(id, enabled) }
            if !viaMonitorPanel {
                let result = EKSLSDisplaySetHDREnabled(id, enabled)
                guard result == 0 else {
                    throw EkranError("Could not turn HDR \(enabled ? "on" : "off") for \(label) (error \(result)).")
                }
            }
            Log.info(Self.category, "\(label): HDR \(enabled ? "on" : "off") requested via \(viaMonitorPanel ? "MonitorPanel" : "SkyLight")")
            verifyHDR(enabled, for: id, label: label, retryWithSkyLight: viaMonitorPanel)
        }
        didChangeConfiguration(id, kind: .settleOnly) { $0.protectedHDR = enabled }
    }

    private func verifyHDR(_ enabled: Bool, for id: DisplayID, label: String, retryWithSkyLight: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.isStopping else { return }
            self.performRefresh(reason: "HDR change")
            guard let info = self.display(id: id), info.isHDREnabled != enabled else { return }
            if retryWithSkyLight, EKSLSDisplaySetHDREnabled(id, enabled) == 0 {
                Log.warning(Self.category, "\(label): MonitorPanel did not change HDR; retried with SkyLight")
                self.verifyHDR(enabled, for: id, label: label, retryWithSkyLight: false)
                return
            }
            Log.error(Self.category, "\(label): HDR is still \(info.isHDREnabled ? "on" : "off")")
            AppState.shared.report(EkranError("\(label) did not turn HDR \(enabled ? "on" : "off")."), context: "HDR")
        }
    }

    // MARK: - Reference presets (XDR / Studio Display)

    public func presets(for id: DisplayID) -> [DisplayPresetInfo] {
        guard isKnownToMonitorPanel(id) else { return [] }
        let raw: [[String: Any]] = MainThread.sync { EKMPCopyPresets(id) ?? [] }
        return raw.compactMap { dict in
            guard let index = Value.int(dict["index"]), index >= 0 else { return nil }
            return DisplayPresetInfo(
                id: index,
                name: Value.string(dict["name"]) ?? "Preset \(index)",
                detail: Value.string(dict["description"]),
                group: Value.int(dict["group"]) ?? 0,
                isActive: Value.bool(dict["isActive"]),
                isValid: Value.bool(dict["isValid"], default: true)
            )
        }
    }

    public func activatePreset(_ presetID: Int, for id: DisplayID) throws {
        let label = displayLabel(id)
        guard let preset = presets(for: id).first(where: { $0.id == presetID }) else {
            throw EkranError("\(label) has no reference preset #\(presetID).")
        }
        guard preset.isValid else { throw EkranError("The preset “\(preset.name)” can't be used on \(label).") }
        if preset.isActive { return }
        let activated: Bool = MainThread.sync { EKMPSetActivePreset(id, UInt(presetID)) }
        guard activated else { throw EkranError("Could not activate the preset “\(preset.name)” on \(label).") }
        Log.info(Self.category, "\(label): reference preset “\(preset.name)” activated")
        // Presets can switch modes, HDR and brightness limits.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.isStopping else { return }
            self.performRefresh(reason: "preset change")
        }
    }

    // MARK: - Underscan

    public func underscanRange(for id: DisplayID) -> ClosedRange<Int>? {
        let properties = monitorPanelProperties(id)
        guard Value.bool(properties["supportsUnderscan"]),
              let lower = Value.int(properties["minUnderscan"]),
              let upper = Value.int(properties["maxUnderscan"]),
              lower < upper else { return nil }
        return lower...upper
    }

    public func underscan(for id: DisplayID) -> Int? {
        let properties = monitorPanelProperties(id)
        guard Value.bool(properties["supportsUnderscan"]) else { return nil }
        return Value.int(properties["underscan"])
    }

    public func setUnderscan(_ value: Int, for id: DisplayID) throws {
        let label = displayLabel(id)
        guard let range = underscanRange(for: id) else { throw EkranError("\(label) does not support underscan.") }
        let clamped = value.clamped(to: range)
        let applied: Bool = MainThread.sync { EKMPSetUnderscan(id, Int32(clamped)) }
        guard applied else { throw EkranError("Could not change the underscan of \(label).") }
        extrasStore.write { $0[id]?.monitorPanel["underscan"] = clamped }
        Log.info(Self.category, "\(label): underscan set to \(clamped) (range \(range.lowerBound)…\(range.upperBound))")
    }

    /// MonitorPanel properties from the last refresh (cheap, any thread; empty when MonitorPanel does not know
    /// the display); queried live only when the display has not been enumerated yet.
    func monitorPanelProperties(_ id: DisplayID) -> [String: Any] {
        if let cached = extrasStore.read({ $0[id]?.monitorPanel }) { return cached }
        guard isKnownToMonitorPanel(id) else { return [:] }
        return MainThread.sync { EKMPCopyDisplayProperties(id) ?? [:] }
    }

    /// False when MonitorPanel is unavailable or did not know the display at the last refresh. Outside a refresh, a
    /// lookup of a display MonitorPanel does not list rebuilds its manager (tens of milliseconds on the main thread),
    /// so such lookups are skipped.
    func isKnownToMonitorPanel(_ id: DisplayID) -> Bool {
        EKMonitorPanelAvailable() && !modeStore.read { $0.unknownToMonitorPanel.contains(id) }
    }
}

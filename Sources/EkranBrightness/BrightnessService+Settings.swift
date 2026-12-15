import Foundation
import EkranCore

/// Reacting to settings changes and persisting the last values per display.
extension BrightnessService {
    // MARK: - Settings changes

    func handleSettingsChanged(_ new: AppSettings) {
        guard started else {
            lastSettings = new
            return
        }
        let old = lastSettings
        lastSettings = new
        guard old != new else { return }

        let oldBrightness = old.brightness
        let newBrightness = new.brightness
        let methodChanged = oldBrightness.softwareDimmingMethod != newBrightness.softwareDimmingMethod
        if BrightnessCurve(oldBrightness) != BrightnessCurve(newBrightness) {
            Log.info(Self.category, "Combined brightness settings changed; re-applying current levels")
            reapplyAll(forceSoftware: methodChanged, softwareOnly: false)
        } else if methodChanged {
            Log.info(Self.category, "Software dimming method: \(newBrightness.softwareDimmingMethod.label)")
            reapplyAll(forceSoftware: true, softwareOnly: true)
        }

        if oldBrightness.xdrMaxBoost != newBrightness.xdrMaxBoost || oldBrightness.xdrMethod != newBrightness.xdrMethod {
            refreshXDRAll(clamp: true)
        }

        if oldBrightness.ddcPollInterval != newBrightness.ddcPollInterval {
            configureTimers()
        }

        if old.displays != new.displays {
            handleDisplaySettingsChanged(old: old.displays, new: new.displays)
        }

        if oldBrightness.syncFromBuiltIn != newBrightness.syncFromBuiltIn || oldBrightness.syncSource != newBrightness.syncSource
            || oldBrightness.syncTargets != newBrightness.syncTargets {
            handleSyncSettingsChanged(newBrightness)
        }
    }

    /// Sync turned on, or its source or targets changed: bring the targets in line with the source right away.
    private func handleSyncSettingsChanged(_ settings: BrightnessSettings) {
        guard settings.syncFromBuiltIn else {
            syncState = SyncState()
            Log.info(Self.category, "Brightness sync off")
            return
        }
        if let source = syncSource() {
            Log.info(Self.category, "Brightness sync: displays follow \(displayName(source))")
        } else if settings.syncSource == nil {
            Log.info(Self.category, "Brightness sync on; it starts when a built-in display is available")
        } else {
            Log.info(Self.category, "Brightness sync on; it starts when the source display is available")
        }
        alignSyncTargets()
    }

    private func handleDisplaySettingsChanged(old: [DisplayKey: DisplaySettings], new: [DisplayKey: DisplaySettings]) {
        for entry in Array(entries.values) {
            let before = old[entry.key] ?? DisplaySettings()
            let after = new[entry.key] ?? DisplaySettings()
            guard before != after else { continue }
            if before.brightnessBackend != after.brightnessBackend || before.ddcEnabled != after.ddcEnabled {
                // A new explicit choice deserves a fresh chance for DDC. (Whether the monitor answers reads is a
                // fact about the monitor: that verdict is kept, and the refresh probes it again anyway.)
                entry.ddcUnresponsive = false
                entry.ddcWriteFailures = 0
                clearDeferredSoftwareLevel(entry)
                Log.info(Self.category, "\(displayName(entry)): brightness preference \(after.brightnessBackend.label), DDC \(after.ddcEnabled ? "on" : "off")")
                // DDC support and the status note depend on the preference: show them right away.
                publish(entry)
                refreshDisplay(entry.id, reason: .settings)
            } else if before.ddcMinValue != after.ddcMinValue || before.ddcMaxValue != after.ddcMaxValue,
                      entry.backend == .ddc, entry.hardwareKnown {
                // Same level, new raw range: rewrite the hardware value.
                reapply(entry, forceSoftware: false, softwareOnly: false)
            }
            if before.xdrAllowed, !after.xdrAllowed, entry.xdrBoost > 1.0001 {
                setXDR(entry, 1)
            }
        }
    }

    /// Re-applies every display's current level with the current curve.
    func reapplyAll(forceSoftware: Bool, softwareOnly: Bool) {
        for entry in entries.values {
            reapply(entry, forceSoftware: forceSoftware, softwareOnly: softwareOnly)
        }
    }

    func reapply(_ entry: DisplayEntry, forceSoftware: Bool, softwareOnly: Bool) {
        guard entry.hasModel, entry.backend != .none else { return }
        // Unknown hardware level (write-only DDC never set): nothing was applied, so nothing to re-apply.
        guard !(entry.usesHardware && !entry.hardwareKnown) else {
            publish(entry)
            return
        }
        animator.cancel(entry.id)
        if softwareOnly {
            sendSoftware(entry, curve.split(entry.target, backend: entry.backend).software, force: forceSoftware)
            entry.current = entry.target
        } else {
            applyOutputs(entry, entry.target, forceSoftware: forceSoftware)
        }
        publish(entry)
    }

    // MARK: - Persistence

    /// Saves savedBrightness / savedContrast / savedVolume about 1 s after the last change.
    func scheduleSave(_ entry: DisplayEntry) {
        let id = entry.id
        entry.saveDebouncer.call { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            self.flushSave(entry)
        }
    }

    func flushSave(_ entry: DisplayEntry) {
        guard entry.dirtyBrightness || entry.dirtyContrast || entry.dirtyVolume else { return }
        let brightness: Double? = entry.dirtyBrightness ? Self.rounded(entry.target) : nil
        let contrast: Double? = entry.dirtyContrast ? entry.contrast.map(Self.rounded) : nil
        // During an emulated mute the meaningful level is the one to restore.
        let volume: Double? = entry.dirtyVolume ? (entry.volumeBeforeMute ?? entry.volume).map(Self.rounded) : nil
        entry.dirtyBrightness = false
        entry.dirtyContrast = false
        entry.dirtyVolume = false
        SettingsStore.shared.updateDisplay(entry.key) { settings in
            if let brightness { settings.savedBrightness = brightness }
            if let contrast { settings.savedContrast = contrast }
            if let volume { settings.savedVolume = volume }
        }
    }

    static func rounded(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }
}

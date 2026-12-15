import Foundation
import EkranCore

/// Contrast, volume, mute, input source and power mode over DDC/CI. State is updated optimistically; failures
/// are surfaced through DisplayControlState.lastError and a (rate-limited) toast.
extension BrightnessService {
    /// MCCS VCP 0x8D values.
    static let mccsMuteOn: UInt16 = 1
    static let mccsMuteOff: UInt16 = 2
    /// Identical values within this window are not re-sent (animation frames, slider jitter).
    static let redundantWriteWindow: TimeInterval = 2

    // MARK: - Contrast

    func performSetContrast(_ value: Double, id: DisplayID) {
        guard let entry = ddcEntry(for: id, action: "contrast") else { return }
        let v = value.clamped(to: 0...1)
        entry.lastExtrasChange = Date()
        entry.contrast = v
        entry.dirtyContrast = true
        writeDDC(entry, .contrast, value: DDCScale.raw(v, max: entry.ddcContrastMax))
        publish(entry)
        scheduleSave(entry)
    }

    // MARK: - Volume & mute

    func performSetVolume(_ value: Double, id: DisplayID) {
        guard let entry = ddcEntry(for: id, action: "volume") else { return }
        guard entry.volume != nil else {
            Log.debug(Self.category, "\(displayName(entry)): the monitor reports no volume control")
            return
        }
        applyVolume(entry, value.clamped(to: 0...1))
    }

    func performStepVolume(_ direction: Int, fine: Bool, id: DisplayID) -> Double? {
        guard started, let entry = ddcEntry(for: id, action: "volume step"), let current = entry.volume else { return nil }
        guard direction != 0 else { return current }
        let keyboard = SettingsStore.shared.settings.keyboard
        let count = max(1, fine ? keyboard.fineStepCount : keyboard.stepCount)
        let next = Stepping.next(from: current, direction: direction, delta: 1 / Double(count)).clamped(to: 0...1)
        applyVolume(entry, next)
        return next
    }

    func performSetMuted(_ muted: Bool, id: DisplayID) {
        guard let entry = ddcEntry(for: id, action: "mute") else { return }
        applyMute(entry, muted, restoreVolume: true)
        publish(entry)
    }

    private func applyVolume(_ entry: DisplayEntry, _ value: Double) {
        entry.lastExtrasChange = Date()
        // Like macOS: changing the volume ends a mute.
        if entry.isMuted == true, value > 0 { applyMute(entry, false, restoreVolume: false) }
        entry.volume = value
        entry.dirtyVolume = true
        writeDDC(entry, .audioVolume, value: DDCScale.raw(value, max: entry.ddcVolumeMax))
        publish(entry)
        scheduleSave(entry)
    }

    /// Uses VCP 0x8D when the monitor implements it; otherwise emulates mute by setting the volume to 0 and
    /// remembering the previous level.
    private func applyMute(_ entry: DisplayEntry, _ muted: Bool, restoreVolume: Bool) {
        entry.lastExtrasChange = Date()
        if entry.muteSupported || entry.volume == nil {
            writeDDC(entry, .audioMute, value: muted ? Self.mccsMuteOn : Self.mccsMuteOff, deduplicate: false)
        } else if muted {
            if entry.volumeBeforeMute == nil { entry.volumeBeforeMute = entry.volume }
            writeDDC(entry, .audioVolume, value: 0)
        } else {
            let restored = entry.volumeBeforeMute ?? entry.volume ?? 0.5
            entry.volumeBeforeMute = nil
            if restoreVolume {
                entry.volume = restored
                writeDDC(entry, .audioVolume, value: DDCScale.raw(restored, max: entry.ddcVolumeMax))
            }
        }
        entry.isMuted = muted
        Log.debug(Self.category, "\(displayName(entry)): \(muted ? "muted" : "unmuted")\(entry.muteSupported ? "" : " (emulated)")")
    }

    // MARK: - Input & power

    func performSetInputSource(_ value: UInt16, id: DisplayID) {
        guard let entry = ddcEntry(for: id, action: "input switch") else { return }
        entry.lastExtrasChange = Date()
        entry.inputSource = value
        Log.info(Self.category, "\(displayName(entry)): switching input to \(inputName(value, for: entry))")
        writeDDC(entry, .inputSource, value: value, deduplicate: false)
        publish(entry)
    }

    func performSetPowerMode(_ mode: DDCPowerMode, id: DisplayID) {
        guard let entry = ddcEntry(for: id, action: "power mode") else { return }
        Log.info(Self.category, "\(displayName(entry)): power mode \(mode.name)")
        writeDDC(entry, .powerMode, value: mode.rawValue, deduplicate: false)
    }

    private func inputName(_ value: UInt16, for entry: DisplayEntry) -> String {
        let names = displaySettings(entry).inputSourceNames
        if let custom = names[String(value)] ?? names[String(format: "0x%02X", value)], !custom.isEmpty { return custom }
        return DDCInputSource.name(for: value)
    }

    // MARK: - Shared DDC plumbing

    /// The entry for a DDC request, or nil (logged) when DDC/CI is not usable on that display.
    private func ddcEntry(for requestedID: DisplayID, action: String) -> DisplayEntry? {
        guard started else { return nil }
        let id = resolveTarget(requestedID)
        guard let entry = ensureEntry(id) else { return nil }
        guard supportsDDC(entry, preference: displaySettings(entry).brightnessBackend) else {
            Log.debug(Self.category, "\(displayName(entry)): \(action) ignored, DDC/CI is not available")
            return nil
        }
        return entry
    }

    /// Writes a VCP value (DDCServicing coalesces rapid writes). A value identical to one sent moments ago is
    /// skipped unless `deduplicate` is false (commands like input switching may be repeated on purpose).
    func writeDDC(_ entry: DisplayEntry, _ code: VCPCode, value: UInt16, deduplicate: Bool = true) {
        guard let ddc = Services.ddc else { return }
        if deduplicate, entry.isRedundant(value, for: code, window: Self.redundantWriteWindow) { return }
        entry.noteRaw(value, for: code)
        let id = entry.id
        ddc.write(code, value: value, for: id) { [weak self] result in
            MainThread.run { self?.handleDDCWriteResult(id: id, code: code, value: value, result: result) }
        }
    }

    private func handleDDCWriteResult(id: DisplayID, code: VCPCode, value: UInt16, result: Result<Void, DDCError>) {
        guard started, let entry = entries[id] else { return }
        switch result {
        case .success:
            if code == .brightness {
                entry.ddcWriteFailures = 0
                if entry.backend == .ddc {
                    var stateChanged = false
                    if !entry.hardwareKnown {
                        entry.hardwareKnown = true
                        stateChanged = true
                    }
                    let checking = entry.ddcSilenceUnconfirmed && displaySettings(entry).brightnessBackend != .hardware
                    var established = false
                    if !entry.levelEstablished, entry.ddcProbed, !checking {
                        entry.levelEstablished = true
                        if !entry.ddcSilenceUnconfirmed && !entry.ddcSilent { cancelDDCRecheck(entry) }
                        stateChanged = true
                        established = true
                    }
                    if entry.lastError != nil {
                        entry.lastError = nil
                        stateChanged = true
                    }
                    if stateChanged { publish(entry) }
                    if established {
                        let keepingUserLevel = entry.lastUserChange > .distantPast
                            && !isChangeSupersededBySync(entry, at: entry.lastUserChange)
                        updateSyncReadiness(entry, keepingUserLevel: keepingUserLevel)
                    }
                    return
                }
            }
            if entry.lastError != nil {
                entry.lastError = nil
                publish(entry)
            }
        case .failure(let error):
            // Allow the same value to be retried by the next change.
            if entry.lastRawSent[code] == value {
                entry.lastRawSent[code] = nil
                entry.lastRawSentAt[code] = nil
            }
            let name = displayName(entry)
            if code == .inputSource || code == .powerMode {
                // Monitors often obey and then drop off the bus without acknowledging: log only.
                Log.info(Self.category, "\(name): no acknowledgement for \(code) = \(value) (\(error.localizedDescription))")
                return
            }
            entry.lastError = "\(code.name): \(error.localizedDescription)"
            Log.error(Self.category, "\(name): DDC write \(code) = \(value) failed: \(error.localizedDescription)")
            if code == .brightness {
                entry.ddcWriteFailures += 1
                if shouldFallBackFromDDC(entry) {
                    entry.ddcUnresponsive = true
                    Log.info(Self.category, "\(name): DDC brightness writes keep failing; switching to software dimming")
                    AppState.shared.notify("\(name) does not respond to DDC brightness commands. Using software dimming instead.")
                    publish(entry)
                    refreshDisplay(id, reason: .manual)
                    return
                }
                if entry.backend == .ddc {
                    if entry.desiredDDCRaw == value { entry.desiredDDCRaw = nil }
                    let checking = entry.ddcSilenceUnconfirmed && displaySettings(entry).brightnessBackend != .hardware
                    if !entry.levelEstablished, entry.ddcProbed, !checking {
                        let remaining = Self.ddcQuietPeriod - Date().timeIntervalSince(entry.lastUserChange) + 0.1
                        scheduleDDCRecheck(entry, after: max(0.5, remaining))
                    }
                }
            }
            reportThrottled(error, key: "\(entry.key.rawValue)#\(code.rawValue)", context: "\(name), \(code.name.lowercased())")
            publish(entry)
        }
    }

    /// Automatic mode only: a channel that never answered reads and rejects brightness writes is not worth keeping.
    private func shouldFallBackFromDDC(_ entry: DisplayEntry) -> Bool {
        entry.backend == .ddc && !entry.ddcReadable && !entry.ddcUnresponsive && entry.ddcWriteFailures >= 3
            && displaySettings(entry).brightnessBackend == .automatic
    }
}

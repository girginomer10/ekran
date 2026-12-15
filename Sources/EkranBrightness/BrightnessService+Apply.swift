import Foundation
import EkranCore

/// Applying brightness: combined value, unified level (brightness + XDR), keyboard steps and the outputs.
extension BrightnessService {
    /// External readings are ignored this long after a user change (the hardware may still report the old level).
    static let nativeQuietPeriod: TimeInterval = 1.2
    static let ddcQuietPeriod: TimeInterval = 2.5
    static let nativeRejectedMessage = "macOS rejected the brightness change."

    // MARK: - Combined brightness

    func applyBrightness(_ value: Double, to requestedID: DisplayID, animated: Bool, origin: ChangeOrigin) {
        guard started else { return }
        let id = resolveTarget(requestedID)
        guard let entry = ensureEntry(id) else {
            Log.debug(Self.category, "Brightness change for unknown display \(id) ignored")
            return
        }
        guard entry.acceptsBrightness else {
            Log.debug(Self.category, "\(displayName(entry)): brightness control is disabled")
            return
        }
        let v = value.clamped(to: 0...1)
        if entry.defersBrightness {
            keepPendingBrightness(entry, v, origin: origin)
            return
        }
        noteUserChange(entry)
        entry.dirtyBrightness = true
        if origin == .user, canDeferSoftwareForLateDDC(entry) {
            entry.deferredSoftwareLevel = v
            entry.deferredSoftwareLevelAt = Date()
        } else {
            clearDeferredSoftwareLevel(entry)
        }
        entry.target = v
        let settings = SettingsStore.shared.settings.brightness
        if animated, settings.smoothTransitions, settings.transitionDuration > 0.01, abs(entry.current - v) > 0.001 {
            animator.animate(id, from: entry.current, to: v, duration: settings.transitionDuration.clamped(to: 0.05...2))
        } else {
            // Slider drags: instant. Hardware writes are asynchronous (native queue / DDC throttle).
            animator.cancel(id)
            applyOutputs(entry, v)
        }
        publish(entry)
        scheduleSave(entry)
        Log.debug(Self.category, "\(displayName(entry)): brightness \(v.percentString) (\(origin.rawValue)\(animated ? ", animated" : ""))")
        levelDidChange(entry, level: v, origin: origin, animated: animated)
    }

    func noteUserChange(_ entry: DisplayEntry) {
        entry.userGeneration &+= 1
        entry.lastUserChange = Date()
        // The user's choice supersedes any pending restore.
        entry.pendingRestore = false
    }

    /// The backend is still being discovered (or a DDC monitor's raw range is not known yet): the latest request is
    /// kept and shown, and applied (and saved) once it can be (applyPendingUserLevel). It supersedes the saved level
    /// that would otherwise be restored.
    private func keepPendingBrightness(_ entry: DisplayEntry, _ value: Double, origin: ChangeOrigin) {
        entry.pendingRestore = false
        entry.pendingUserLevel = value
        entry.pendingUserLevelAt = Date()
        entry.pendingUserOrigin = origin
        animator.cancel(entry.id)
        setModelTarget(entry, value)
        publish(entry)
        Log.debug(Self.category, "\(displayName(entry)): brightness \(value.percentString) (\(origin.rawValue)) kept until the brightness control is known")
    }

    // MARK: - Unified level & XDR

    /// Highest unified level reachable for this display (2 = full XDR range).
    func maxLevel(_ entry: DisplayEntry) -> Double {
        guard entry.supportsXDR, SettingsStore.shared.settings.brightness.xdrInUnifiedRange,
              displaySettings(entry).xdrAllowed else { return 1 }
        return 2
    }

    /// `ceiling` overrides the normal limit (used by keyboard steps to step down inside an XDR boost that was
    /// enabled outside the unified range).
    func applyLevel(_ level: Double, to requestedID: DisplayID, animated: Bool, origin: ChangeOrigin, ceiling: Double? = nil) {
        guard started else { return }
        let id = resolveTarget(requestedID)
        guard let entry = ensureEntry(id), entry.acceptsBrightness else { return }
        refreshXDR(entry)
        let limit = max(0, ceiling ?? maxLevel(entry))
        let l = level.clamped(to: 0...limit)
        if l <= 1 {
            if entry.xdrBoost > 1.0001 { setXDR(entry, 1) }
            applyBrightness(l, to: id, animated: animated, origin: origin)
        } else {
            applyBrightness(1, to: id, animated: animated, origin: origin)
            setXDR(entry, 1 + (l - 1) * (entry.maxXDRBoost - 1))
        }
    }

    func performStep(_ direction: Int, fine: Bool, id requestedID: DisplayID) -> Double {
        guard started else { return 1 }
        let id = resolveTarget(requestedID)
        guard let entry = ensureEntry(id) else { return 1 }
        refreshXDR(entry)
        // While the backend is being discovered this is the published level (requested meanwhile, or saved); the
        // step is kept and applied once the backend is known.
        let current = entry.unifiedLevel
        guard direction != 0, entry.acceptsBrightness else { return current }
        let keyboard = SettingsStore.shared.settings.keyboard
        let count = max(1, fine ? keyboard.fineStepCount : keyboard.stepCount)
        let ceiling = maxLevel(entry)
        var next = Stepping.next(from: current, direction: direction, delta: 1 / Double(count))
        if direction > 0 {
            guard current < ceiling - 1e-9 else { return current }
            // Pause at exactly 100 % before continuing into the XDR range.
            if current < 1 - 1e-6, next > 1 { next = 1 }
            next = min(next, ceiling)
        } else {
            // Leaving the XDR range also stops at 100 % first.
            if current > 1 + 1e-6, next < 1 { next = 1 }
            next = max(next, 0)
        }
        guard abs(next - current) > 1e-9 else { return current }
        applyLevel(next, to: id, animated: SettingsStore.shared.settings.brightness.smoothTransitions,
                   origin: .user, ceiling: max(ceiling, current))
        return entry.unifiedLevel
    }

    func applyXDRBoost(_ factor: Double, to requestedID: DisplayID) {
        guard started else { return }
        let id = resolveTarget(requestedID)
        guard let entry = ensureEntry(id) else { return }
        refreshXDR(entry)
        var f = factor
        if f > 1, !displaySettings(entry).xdrAllowed {
            Log.info(Self.category, "\(displayName(entry)): XDR boost is turned off for this display")
            f = 1
        }
        if f > 1, !entry.supportsXDR {
            Log.info(Self.category, "\(displayName(entry)): XDR boost is not available (no EDR headroom)")
        }
        setXDR(entry, f)
    }

    /// Applies an XDR boost factor (clamped to 1...max) through ColorServicing and publishes it.
    func setXDR(_ entry: DisplayEntry, _ factor: Double) {
        guard let color = Services.color else { return }
        let f = factor.clamped(to: 1...max(1, entry.maxXDRBoost))
        guard abs(f - entry.xdrBoost) > 0.0001 || abs(color.xdrBoost(for: entry.id) - f) > 0.0001 else { return }
        color.setXDRBoost(f, for: entry.id)
        entry.xdrBoost = f
        publish(entry)
        Log.debug(Self.category, "\(displayName(entry)): XDR boost ×\(String(format: "%.2f", f))")
    }

    // MARK: - Outputs

    func animationFrame(id: DisplayID, value: Double, finished: Bool) {
        guard started, let entry = entries[id] else { return }
        let wasKnown = entry.hardwareKnown
        applyOutputs(entry, value)
        if entry.hardwareKnown != wasKnown { publish(entry) }
    }

    /// Splits a combined value into its parts and sends each to its backend.
    func applyOutputs(_ entry: DisplayEntry, _ value: Double, forceSoftware: Bool = false) {
        let parts = curve.split(value, backend: entry.backend)
        if let hardware = parts.hardware {
            switch entry.backend {
            case .native: sendNative(entry, hardware)
            case .ddc: sendDDC(entry, hardware)
            case .software, .none: break
            }
        }
        sendSoftware(entry, parts.software, force: forceSoftware)
        entry.current = value
    }

    func sendSoftware(_ entry: DisplayEntry, _ value: Double, force: Bool = false) {
        let v = value.clamped(to: 0...1)
        // Compare with what ColorServicing really holds too: it may have been reset behind our back.
        let applied = Services.color?.softwareBrightness(for: entry.id) ?? entry.lastSoftwareSent
        let epsilon = BrightnessCurve.softwareEpsilon
        guard force || abs(v - entry.lastSoftwareSent) > epsilon || abs(v - applied) > epsilon else { return }
        entry.lastSoftwareSent = v
        Services.color?.setSoftwareBrightness(v, for: entry.id)
    }

    func sendNative(_ entry: DisplayEntry, _ value: Double) {
        // Identical values are only skipped within a gesture; later the system may have changed the level.
        if let last = entry.lastNativeSent, abs(last - value) < 0.0005,
           Date().timeIntervalSince(entry.lastNativeSentAt) < Self.redundantWriteWindow { return }
        entry.lastNativeSent = value
        entry.lastNativeSentAt = Date()
        entry.hardwareKnown = true
        nativeIO.write(entry.id, value: value) { [weak self] id, accepted in
            if accepted { self?.nativeWriteRecovered(id) } else { self?.nativeWriteFailed(id) }
        }
    }

    func nativeWriteFailed(_ id: DisplayID) {
        guard started, let entry = entries[id] else { return }
        entry.lastNativeSent = nil
        let name = displayName(entry)
        entry.lastError = Self.nativeRejectedMessage
        Log.error(Self.category, "\(name): DisplayServices rejected a brightness change")
        reportThrottled(EkranError(Self.nativeRejectedMessage), key: "\(entry.key.rawValue)#native", context: "Brightness of \(name)")
        publish(entry)
        // The panel kept its previous level: read it so the published brightness shows what is really on screen.
        let generation = entry.userGeneration
        nativeIO.read(id) { [weak self] value in
            guard let self, self.started, let entry = self.entries[id], let hardware = value, entry.backend == .native,
                  entry.userGeneration == generation, !self.animator.isAnimating(id) else { return }
            self.adoptNativeReading(entry, hardware)
        }
    }

    /// DisplayServices accepts writes again: drop the error it caused.
    func nativeWriteRecovered(_ id: DisplayID) {
        guard started, let entry = entries[id], entry.lastError == Self.nativeRejectedMessage else { return }
        entry.lastError = nil
        publish(entry)
    }

    /// DDC writes go through a per-display throttle (≤ ~12/s). The flush reads the latest desired value when it
    /// fires, so a delayed write can never overwrite a newer one.
    func sendDDC(_ entry: DisplayEntry, _ value: Double) {
        entry.desiredDDCRaw = ddcRange(entry).raw(for: value)
        let id = entry.id
        entry.ddcThrottler.call { [weak self] in self?.flushDDCBrightness(id) }
    }

    func flushDDCBrightness(_ id: DisplayID) {
        guard started, let entry = entries[id], entry.backend == .ddc, let raw = entry.desiredDDCRaw else { return }
        writeDDC(entry, .brightness, value: raw)
    }
}

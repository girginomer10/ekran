import Foundation
import CoreGraphics
import EkranCore

// MARK: - Gamma table

/// One display transfer table: a per-channel ramp of values 0...1 (values > 1 only while EDR is active).
struct GammaTable: Equatable {
    var red: [CGGammaValue]
    var green: [CGGammaValue]
    var blue: [CGGammaValue]

    var count: Int { red.count }

    /// Entries requested from CoreGraphics. The hardware LUT is usually larger (1024 on Apple Silicon);
    /// CoreGraphics resamples it to the requested size and back, so 256 entries cover the full range.
    static let capacity: UInt32 = 256

    /// Reads the current table of a display. nil when the display has no accessible transfer table.
    static func read(from id: DisplayID, capacity: UInt32 = GammaTable.capacity) -> GammaTable? {
        let size = Int(max(2, capacity))
        var red = [CGGammaValue](repeating: 0, count: size)
        var green = [CGGammaValue](repeating: 0, count: size)
        var blue = [CGGammaValue](repeating: 0, count: size)
        var sampleCount: UInt32 = 0
        let error = CGGetDisplayTransferByTable(id, UInt32(size), &red, &green, &blue, &sampleCount)
        guard error == .success, sampleCount > 0 else { return nil }
        let n = min(Int(sampleCount), size)
        return GammaTable(red: Array(red[0..<n]), green: Array(green[0..<n]), blue: Array(blue[0..<n]))
    }

    /// A linear ramp (fallback base table when the captured one is unusable).
    static func linear(count: Int) -> GammaTable {
        let n = max(2, count)
        let ramp = (0..<n).map { CGGammaValue(Double($0) / Double(n - 1)) }
        return GammaTable(red: ramp, green: ramp, blue: ramp)
    }

    /// Sets this table on a display.
    @discardableResult
    func write(to id: DisplayID) -> CGError {
        red.withUnsafeBufferPointer { r in
            green.withUnsafeBufferPointer { g in
                blue.withUnsafeBufferPointer { b in
                    CGSetDisplayTransferByTable(id, UInt32(count), r.baseAddress, g.baseAddress, b.baseAddress)
                }
            }
        }
    }

    /// A few entries per channel — enough to notice when somebody else replaced the table.
    var signature: [CGGammaValue] {
        guard count > 0 else { return [] }
        let indices = [0, count / 4, count / 2, (3 * count) / 4, count - 1]
        return indices.flatMap { [red[$0], green[$0], blue[$0]] }
    }

    /// Plausible as a display's base table: finite values and not collapsed to (near) black.
    var isPlausibleBase: Bool {
        guard count >= 2 else { return false }
        guard red.allSatisfy(\.isFinite), green.allSatisfy(\.isFinite), blue.allSatisfy(\.isFinite) else { return false }
        let top = max(red.max() ?? 0, green.max() ?? 0, blue.max() ?? 0)
        return top >= 0.25
    }
}

// MARK: - Composition

/// Everything that shapes a display's table besides its original (ColorSync) ramp.
struct GammaInputs: Equatable {
    var adjustment: ColorAdjustment = .identity
    /// Software dimming applied through the table (1 = none). Only set for the gamma dimming method.
    var brightness: Double = 1
    /// XDR gain (> 1 only for XDRUpscalingMethod.gamma while its EDR trigger window keeps the headroom open).
    var xdrGain: Double = 1
    /// Software dimming the user sees on this display from either method (gamma table or overlay; 1 = none). Not
    /// applied here: together with `minimumLevel` it bounds how far the color gains may darken the display further.
    var dimming: Double = 1
    /// The darkest level color gains and software dimming may reach together (minimum software brightness).
    var minimumLevel: Double = VisibilityFloor.defaultMinimumLevel

    var isNeutral: Bool {
        adjustment.isIdentity && brightness >= 0.9995 && xdrGain <= 1.0005
    }
}

enum GammaComposer {
    /// Final value per channel c and index i:
    ///   v = original_c[i]; invert → 1 - v; v = v^gamma; v = (v - 0.5)·contrast + 0.5;
    ///   v = black + v·(1 - black); v *= channelGain_c (see `channelGains`); clamp 0...1; v *= brightness; v *= xdrGain.
    static func compose(original: GammaTable, inputs: GammaInputs) -> GammaTable {
        let adjustment = inputs.adjustment.sanitized
        let gains = channelGains(adjustment, dimming: inputs.dimming, minimumLevel: inputs.minimumLevel)
        let exponent = adjustment.gamma
        let contrast = adjustment.contrast
        let black = adjustment.blackLevel
        let invert = adjustment.invert
        let brightness = inputs.brightness.isFinite ? inputs.brightness.clamped(to: 0...1) : 1
        let gain = inputs.xdrGain.isFinite ? max(1, inputs.xdrGain) : 1

        func channel(_ source: [CGGammaValue], _ channelGain: Double) -> [CGGammaValue] {
            source.map { raw in
                var v = Double(raw)
                if invert { v = 1 - v }
                v = max(0, v)
                if exponent != 1 { v = pow(v, exponent) }
                v = (v - 0.5) * contrast + 0.5
                v = black + v * (1 - black)
                v *= channelGain
                v = min(max(v, 0), 1)
                v *= brightness
                v *= gain
                return CGGammaValue(v)
            }
        }

        return GammaTable(red: channel(original.red, gains.r),
                          green: channel(original.green, gains.g),
                          blue: channel(original.blue, gains.b))
    }

    /// Per-channel gain × white-point multiplier of a sanitized adjustment, kept visible: when the brightest channel
    /// falls below max(0.1, minimumLevel) — or below minimumLevel together with the software `dimming` — all three are
    /// scaled up by the same factor (all-zero gains become a neutral grey at that level). Tints and single-channel looks
    /// stay possible; turning the display black (gains at 0, a white point that removes the only remaining channel,
    /// low gains on top of maximum dimming) does not.
    static func channelGains(_ adjustment: ColorAdjustment, dimming: Double,
                             minimumLevel: Double) -> (r: Double, g: Double, b: Double) {
        let temperature = ColorAdjustment.rgbMultipliers(forKelvin: adjustment.temperature)
        let r = adjustment.redGain * temperature.r
        let g = adjustment.greenGain * temperature.g
        let b = adjustment.blueGain * temperature.b
        let floor = VisibilityFloor.minimumLevel(minimumLevel)
        // Dimming never goes below the floor itself, so floor / dimming ≤ 1.
        let dimmed = dimming.isFinite ? dimming.clamped(to: floor...1) : 1
        let required = min(1, max(VisibilityFloor.colorGainPeak, floor / dimmed))
        let peak = max(r, g, b)
        guard peak < required else { return (r, g, b) }
        guard peak > 0 else { return (required, required, required) }
        let scale = required / peak
        return (r * scale, g * scale, b * scale)
    }
}

// MARK: - Controller

/// Owns the transfer tables of every display: captures the originals, composes and writes tables on a
/// private serial queue (rapid updates are coalesced), restores the original when a display becomes
/// neutral, and runs a watchdog that re-applies tables the system replaced (wake, reconfiguration,
/// Night Shift, ColorSync resets). Thread-safe.
final class GammaController {
    private struct DisplayState {
        /// The display's base table (its ColorSync profile vcgt), captured while we had not modified it.
        var original: GammaTable?
        var inputs = GammaInputs()
        /// The non-neutral table we last wrote; nil while the display shows its original table.
        var applied: GammaTable?
        /// Samples CoreGraphics reported right after writing `applied` (accounts for LUT quantization).
        var expectedSignature: [CGGammaValue] = []
        var capability: Bool?
        var lastProbe: Date = .distantPast
        var recentResets: [Date] = []
        var watchdogPausedUntil: Date = .distantPast
    }

    private let queue = DispatchQueue(label: "app.ekran.color.gamma", qos: .userInitiated)
    private let lock = NSLock()
    private var displays: [DisplayID: DisplayState] = [:]
    private var dirty: Set<DisplayID> = []
    private var flushScheduled = false
    private var watchdog: DispatchSourceTimer?

    /// Readback tolerance: the hardware LUT quantizes values (10+ bit), so compare loosely.
    private static let watchdogTolerance: CGGammaValue = 0.01
    /// Pause after CGDisplayRestoreColorSyncSettings before reading tables back (gamma queue only).
    private static let restoreSettleMicroseconds: useconds_t = 50_000

    // MARK: Lifecycle

    /// Restores ColorSync's tables on every display (undoing anything a crashed instance left behind),
    /// captures each online display's original table and starts the watchdog.
    func start(displays ids: [DisplayID]) {
        queue.async { [self] in
            lock.lock()
            let written = displays.compactMapValues { $0.applied != nil ? $0.expectedSignature : nil }
            for id in displays.keys {
                displays[id]?.applied = nil
                displays[id]?.expectedSignature = []
            }
            lock.unlock()
            CGDisplayRestoreColorSyncSettings()
            usleep(Self.restoreSettleMicroseconds)
            for id in ids { capture(id, replacing: true, unlessMatching: written[id]) }
            Log.info(colorLog, "Captured original gamma tables of \(ids.count) display(s)")
        }
        startWatchdog()
    }

    func stop() {
        stopWatchdog()
    }

    /// Blocks until every queued gamma operation has run (used at quit). Never call from the gamma queue.
    func waitUntilIdle() {
        queue.sync {}
    }

    /// Runs `block` on the gamma queue after everything queued so far.
    func afterPendingWork(_ block: @escaping () -> Void) {
        queue.async(execute: block)
    }

    // MARK: Displays

    /// Captures the original table of a (newly connected) display.
    func captureOriginal(for id: DisplayID) {
        queue.async { [self] in capture(id, replacing: false) }
    }

    /// Drops everything known about a display that went away.
    func forget(_ id: DisplayID) {
        lock.lock()
        displays[id] = nil
        dirty.remove(id)
        lock.unlock()
    }

    /// True when CoreGraphics exposes a transfer table for the display. Cached; failures are re-probed after 5 s.
    func supportsGamma(_ id: DisplayID) -> Bool {
        lock.lock()
        if let state = displays[id], let capability = state.capability,
           capability || Date().timeIntervalSince(state.lastProbe) < 5 {
            lock.unlock()
            return capability
        }
        lock.unlock()

        let table = GammaTable.read(from: id)
        lock.lock()
        defer { lock.unlock() }
        var state = displays[id] ?? DisplayState()
        state.capability = (table != nil)
        state.lastProbe = Date()
        if state.original == nil, state.applied == nil, let table, table.isPlausibleBase {
            state.original = table
            if !state.inputs.isNeutral {
                dirty.insert(id)
                scheduleFlushLocked()
            }
        }
        displays[id] = state
        return table != nil
    }

    // MARK: Inputs

    /// Sets what the display's table should express. Writes are coalesced on the gamma queue.
    func setInputs(_ inputs: GammaInputs, for id: DisplayID) {
        lock.lock()
        defer { lock.unlock() }
        var state = displays[id] ?? DisplayState()
        guard state.inputs != inputs else { return }
        state.inputs = inputs
        displays[id] = state
        dirty.insert(id)
        scheduleFlushLocked()
    }

    /// Re-writes every non-neutral table (after wake / reconfiguration, which can reset them silently).
    func reapplyAll() {
        queue.async { [self] in
            lock.lock()
            let ids = displays.filter { !$0.value.inputs.isNeutral }.map(\.key)
            lock.unlock()
            for id in ids.sorted() { apply(id, force: true) }
        }
    }

    /// Re-writes one display's table even if it looks unchanged.
    func reapply(_ id: DisplayID) {
        queue.async { [self] in apply(id, force: true) }
    }

    /// Re-reads the base tables — needed after a color profile change because the profile's vcgt is the base —
    /// and re-applies every non-neutral table on top of the new bases.
    func recaptureOriginals(displays ids: [DisplayID]) {
        queue.async { [self] in
            lock.lock()
            // What we had written: a table still matching it after the restore was not reset (yet) and must
            // never be adopted as a base (that would compound our own adjustments).
            let written = displays.compactMapValues { $0.applied != nil ? $0.expectedSignature : nil }
            for id in displays.keys {
                displays[id]?.applied = nil
                displays[id]?.expectedSignature = []
            }
            lock.unlock()
            // Our tables hide the new base: let ColorSync reload every display's table from its profile, then read it.
            CGDisplayRestoreColorSyncSettings()
            usleep(Self.restoreSettleMicroseconds)
            // capture() schedules a re-apply for every display with non-neutral inputs.
            for id in ids { capture(id, replacing: true, unlessMatching: written[id]) }
        }
    }

    /// CGDisplayRestoreColorSyncSettings for every display; forgets our tables and resets inputs to neutral.
    /// Inputs are reset right away, so inputs set after this call are applied on top of the restored tables.
    /// `wait` blocks until the restore ran (only for quitting; never call it with `wait` from the gamma queue).
    func restoreColorSync(wait: Bool) {
        lock.lock()
        for id in displays.keys { displays[id]?.inputs = GammaInputs() }
        dirty.removeAll()
        lock.unlock()
        let work = { [self] in
            CGDisplayRestoreColorSyncSettings()
            lock.lock()
            for (id, state) in displays {
                displays[id]?.applied = nil
                displays[id]?.expectedSignature = []
                if !state.inputs.isNeutral { dirty.insert(id) }
            }
            if !dirty.isEmpty { scheduleFlushLocked() }
            lock.unlock()
            Log.info(colorLog, "Restored ColorSync gamma tables")
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    // MARK: Queue work

    /// Must be called with `lock` held.
    private func scheduleFlushLocked() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.async { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        let ids = dirty
        dirty.removeAll()
        flushScheduled = false
        lock.unlock()
        for id in ids.sorted() { apply(id, force: false) }
    }

    /// Captures `id`'s current table as its original. Runs on the gamma queue.
    /// `unlessMatching`: samples of a table we wrote earlier — a table matching them is not adopted.
    private func capture(_ id: DisplayID, replacing: Bool, unlessMatching written: [CGGammaValue]? = nil) {
        let table = GammaTable.read(from: id)
        lock.lock()
        defer { lock.unlock() }
        var state = displays[id] ?? DisplayState()
        state.lastProbe = Date()
        state.capability = (table != nil)
        guard let table else {
            displays[id] = state
            Log.debug(colorLog, "Display \(id) exposes no gamma table")
            return
        }
        if state.original == nil || replacing {
            let showsOwnTable = (state.applied != nil && Self.matches(table.signature, state.expectedSignature, tolerance: Self.watchdogTolerance))
                || (written.map { Self.matches(table.signature, $0, tolerance: Self.watchdogTolerance) } ?? false)
            if showsOwnTable, state.original != nil {
                // The display still shows our own table — keep the original we know.
            } else if table.isPlausibleBase {
                state.original = table
                // Whatever we had written is gone (the display shows a system table now).
                state.applied = nil
                state.expectedSignature = []
            } else if state.original == nil {
                state.original = GammaTable.linear(count: table.count)
                Log.warning(colorLog, "Display \(id) reported an unusable gamma table; using a linear ramp as its base")
            }
        }
        displays[id] = state
        if !state.inputs.isNeutral, state.applied == nil, state.original != nil {
            dirty.insert(id)
            scheduleFlushLocked()
        }
    }

    /// Composes and writes the table for `id`. Runs on the gamma queue.
    private func apply(_ id: DisplayID, force: Bool) {
        lock.lock()
        let exists = displays[id] != nil
        let needsCapture = exists && displays[id]?.original == nil
        lock.unlock()
        guard exists else { return }
        if needsCapture { capture(id, replacing: false) }

        lock.lock()
        guard let state = displays[id], let original = state.original else {
            lock.unlock()
            return
        }
        let inputs = state.inputs
        let previous = state.applied
        lock.unlock()

        if inputs.isNeutral {
            // Only touch displays we modified; re-apply the captured original instead of
            // CGDisplayRestoreColorSyncSettings (which would reset every display).
            guard previous != nil else { return }
            let error = original.write(to: id)
            lock.lock()
            displays[id]?.applied = nil
            displays[id]?.expectedSignature = []
            lock.unlock()
            if error == .success {
                Log.debug(colorLog, "Display \(id): original gamma table restored")
            } else {
                Log.error(colorLog, "Display \(id): restoring the original gamma table failed (CGError \(error.rawValue))")
            }
            return
        }

        let table = GammaComposer.compose(original: original, inputs: inputs)
        if !force, let previous, previous == table { return }
        let error = table.write(to: id)
        guard error == .success else {
            Log.error(colorLog, "Display \(id): CGSetDisplayTransferByTable failed (CGError \(error.rawValue))")
            return
        }
        let intended = table.signature
        let readback = GammaTable.read(from: id, capacity: UInt32(table.count))?.signature ?? []
        let expected = Self.matches(readback, intended, tolerance: 0.02) ? readback : intended
        lock.lock()
        displays[id]?.applied = table
        displays[id]?.expectedSignature = expected
        lock.unlock()
    }

    // MARK: Watchdog

    private func startWatchdog() {
        lock.lock()
        defer { lock.unlock() }
        guard watchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(400))
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        watchdog = timer
    }

    private func stopWatchdog() {
        lock.lock()
        let timer = watchdog
        watchdog = nil
        lock.unlock()
        timer?.cancel()
    }

    /// Compares a few samples of every table we set with what the display currently has.
    private func watchdogTick() {
        let now = Date()
        lock.lock()
        let candidates: [(id: DisplayID, expected: [CGGammaValue], count: Int)] = displays.compactMap { id, state in
            guard let applied = state.applied, !state.expectedSignature.isEmpty, state.watchdogPausedUntil <= now else { return nil }
            return (id, state.expectedSignature, applied.count)
        }
        lock.unlock()

        for candidate in candidates {
            // A display that is asleep or going away may not answer; try again next tick.
            guard let current = GammaTable.read(from: candidate.id, capacity: UInt32(candidate.count)) else { continue }
            if Self.matches(current.signature, candidate.expected, tolerance: Self.watchdogTolerance) { continue }
            guard registerReset(candidate.id, at: now) else { continue }
            Log.info(colorLog, "Display \(candidate.id): gamma table was replaced by the system; re-applying")
            apply(candidate.id, force: true)
        }
    }

    /// Returns false — and pauses the watchdog for that display — when resets happen too often,
    /// which means another app keeps writing the table (fighting it would only flicker).
    private func registerReset(_ id: DisplayID, at now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var state = displays[id] else { return false }
        state.recentResets = state.recentResets.filter { now.timeIntervalSince($0) < 30 } + [now]
        if state.recentResets.count > 6 {
            state.recentResets.removeAll()
            state.watchdogPausedUntil = now.addingTimeInterval(20)
            displays[id] = state
            Log.warning(colorLog, "Display \(id): another app keeps replacing the gamma table; pausing the watchdog for 20 s")
            return false
        }
        displays[id] = state
        return true
    }

    /// Element-wise comparison. Values are clamped to 1 first because readbacks above 1 (EDR) may be clamped.
    static func matches(_ a: [CGGammaValue], _ b: [CGGammaValue], tolerance: CGGammaValue) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        for i in a.indices where abs(min(a[i], 1) - min(b[i], 1)) > tolerance {
            return false
        }
        return true
    }
}

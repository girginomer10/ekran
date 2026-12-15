import Foundation
import EkranCore

// MARK: - Reasons & origins

/// Why a display is being (re)read. Only `.launch` and `.connected` restore saved values.
enum RefreshReason: String {
    case launch, connected, manual, wake, settings

    var restoresSavedValues: Bool { self == .launch || self == .connected }
}

/// Who initiated a brightness change.
enum ChangeOrigin: String {
    /// UI slider, keyboard, CLI, presets, automation rules.
    case user
    /// Following the sync source (BrightnessSettings.syncFromBuiltIn / syncSource). Never passed on again.
    case sync
    /// Read back from the hardware: brightness keys handled by macOS, ambient light, monitor buttons, a refresh.
    case external
}

/// Brightness sync bookkeeping: the source the targets were aligned to, the last level passed on and when it was set.
struct SyncState {
    var sourceID: DisplayID?
    var level: Double?
    var updatedAt: Date?
}

// MARK: - Combined brightness curve

/// Maps the single user-facing *combined* brightness (0...1) onto its hardware part (native backlight or DDC)
/// and its software part (gamma table / overlay), and back.
///
/// Combined mode on hardware backends: the lowest `share` of the range is software dimming with the backlight
/// at its minimum; above it the hardware is driven and software dimming is off. Software-only backends map the
/// whole range onto software dimming, never going below `minimumSoftware` (no black screen).
struct BrightnessCurve: Equatable {
    let combined: Bool
    let share: Double
    let minimumSoftware: Double

    /// Hardware readings at or below this count as "backlight at minimum".
    static let hardwareZero = 0.004
    /// Software factors closer than this are considered equal.
    static let softwareEpsilon = 0.0005

    init(_ settings: BrightnessSettings) {
        combined = settings.combinedBrightness
        share = settings.combinedSoftwareShare.clamped(to: 0.05...0.5)
        minimumSoftware = settings.minimumSoftwareBrightness.clamped(to: 0.02...0.5)
    }

    struct Parts: Equatable {
        /// Hardware level 0...1 (nil for software-only / disabled backends).
        var hardware: Double?
        /// Software dimming factor 0...1 (1 = not dimmed).
        var software: Double
    }

    func split(_ value: Double, backend: BrightnessBackend) -> Parts {
        let v = value.clamped(to: 0...1)
        switch backend {
        case .native, .ddc:
            guard combined else { return Parts(hardware: v, software: 1) }
            if v >= share {
                return Parts(hardware: ((v - share) / (1 - share)).clamped(to: 0...1), software: 1)
            }
            return Parts(hardware: 0, software: softwareLevel(forFraction: v / share))
        case .software:
            return Parts(hardware: nil, software: softwareLevel(forFraction: v))
        case .none:
            return Parts(hardware: nil, software: 1)
        }
    }

    /// Combined value for a hardware reading, given the software factor currently applied. With the backlight at
    /// its minimum and software dimming active, the value lies inside the software share.
    func combinedValue(hardware: Double, software: Double) -> Double {
        let hw = hardware.clamped(to: 0...1)
        guard combined else { return hw }
        if hw <= Self.hardwareZero, software < 1 - Self.softwareEpsilon {
            return share * fraction(forSoftware: software)
        }
        return share + hw * (1 - share)
    }

    /// Combined value for the software-only backend.
    func combinedValue(software: Double) -> Double {
        fraction(forSoftware: software)
    }

    private func softwareLevel(forFraction f: Double) -> Double {
        minimumSoftware + (1 - minimumSoftware) * f.clamped(to: 0...1)
    }

    private func fraction(forSoftware software: Double) -> Double {
        ((software - minimumSoftware) / (1 - minimumSoftware)).clamped(to: 0...1)
    }
}

// MARK: - DDC scaling

/// Raw DDC brightness range used for 0...100 % hardware brightness:
/// DisplaySettings.ddcMinValue/ddcMaxValue, bounded by the maximum the monitor reported.
struct DDCRange: Equatable {
    let minRaw: Int
    let maxRaw: Int

    init(settings: DisplaySettings, reportedMax: UInt16?) {
        let reported: Int? = reportedMax.flatMap { $0 > 0 ? Int($0) : nil }
        var upper = settings.ddcMaxValue ?? reported ?? 100
        if let reported { upper = min(upper, reported) }
        upper = upper.clamped(to: 1...Int(UInt16.max))
        minRaw = (settings.ddcMinValue ?? 0).clamped(to: 0...(upper - 1))
        maxRaw = upper
    }

    func raw(for hardware: Double) -> UInt16 {
        let value = Double(minRaw) + hardware.clamped(to: 0...1) * Double(maxRaw - minRaw)
        return UInt16(value.rounded().clamped(to: 0...Double(UInt16.max)))
    }

    func hardware(for raw: UInt16) -> Double {
        guard maxRaw > minRaw else { return 0 }
        return ((Double(raw) - Double(minRaw)) / Double(maxRaw - minRaw)).clamped(to: 0...1)
    }
}

enum DDCScale {
    /// 0...1 → raw value using the probed maximum (100 when unknown).
    static func raw(_ value: Double, max: UInt16?) -> UInt16 {
        let upper = Double(max.flatMap { $0 > 0 ? $0 : nil } ?? 100)
        return UInt16((value.clamped(to: 0...1) * upper).rounded())
    }

    /// Some monitors put vendor data in the high byte of VCP 0x60; MCCS input values live in the low byte.
    static func normalizedInputSource(_ raw: UInt16) -> UInt16 {
        raw > 0xFF ? raw & 0xFF : raw
    }
}

// MARK: - Stepping

enum Stepping {
    /// Next value on a grid of `delta` in `direction`, so repeated key presses land on even steps (like macOS):
    /// 0.53 with 1/16 steps goes up to 0.5625 and down to 0.5.
    static func next(from current: Double, direction: Int, delta: Double) -> Double {
        guard delta > 0, direction != 0 else { return current }
        let position = current / delta
        let index = direction > 0 ? (position + 1e-6).rounded(.down) + 1 : (position - 1e-6).rounded(.up) - 1
        return index * delta
    }
}

// MARK: - Per-display model

/// Everything the service knows about one online display. Main thread only.
final class DisplayEntry {
    let id: DisplayID
    private(set) var key: DisplayKey
    private(set) var kind: DisplayKind
    let createdAt = Date()

    // MARK: Backend detection
    var backend: BrightnessBackend = .none
    /// The backend is not chosen yet: DDC discovery may still find a channel for this external display. Nothing is
    /// applied or restored meanwhile; it is published as `.none` with DisplayControlState.isPending, and brightness
    /// requests are kept in `pendingUserLevel`.
    var awaitingDDC = false
    var discoveryCheck: DispatchWorkItem?
    var discoveryCheckDeadline: Date?
    /// DisplayServices can drive this panel (built-in / Apple displays).
    var canNative = false
    /// A DDC channel was matched to this display and DDC is enabled for it.
    var ddcAvailable = false
    var ddcProbed = false
    var ddcReadable = false
    /// When the first probe of the current run of probes without any DDC answer finished (nil = the last probe got
    /// an answer). A matched channel says nothing about whether the monitor really speaks DDC/CI.
    var ddcSilentSince: Date?
    /// Two probes, at least `BrightnessService.ddcConfirmDelay` apart, got no answer to any read: automatic
    /// detection gives up on DDC (software dimming) unless the user forces Hardware for a write-only monitor.
    var ddcSilent = false
    /// Scheduled re-probe: confirms a silent channel, or checks it again some time after wake.
    var ddcRecheck: DispatchWorkItem?
    /// The monitor answered a DDC read while connected, so it speaks DDC/CI: later silence means it is asleep or
    /// busy (e.g. still waking up), not that DDC/CI is off. Kept when the channel is rebuilt (same monitor).
    var ddcAnswered = false
    /// Brightness writes kept failing on a channel that never answered reads (automatic mode → software).
    var ddcUnresponsive = false
    var ddcWriteFailures = 0
    /// The "brightness cannot be read" notice was logged for this display.
    var reportedWriteOnly = false

    // MARK: Brightness model
    /// A target has been established (read, restored or set by the user).
    var hasModel = false
    /// The current backend has produced a real level (read back, restored or derived from what is on screen); a
    /// freshly chosen DDC backend only gets there with its probe. Sync relies on it.
    var levelEstablished = false
    /// Readiness last reported to sync (see BrightnessService.updateSyncReadiness).
    var syncReady = false
    /// Combined brightness 0...1 the user asked for (published).
    var target: Double = 1
    /// The latest brightness request made while it could not be applied yet (see `defersBrightness`); `target` shows
    /// it meanwhile. Once the backend is known it is applied instead of the saved level and instead of the monitor's
    /// own reading (BrightnessService.applyPendingUserLevel).
    var pendingUserLevel: Double?
    /// When `pendingUserLevel` was requested, so a newer sync-source change supersedes it.
    var pendingUserLevelAt: Date?
    /// Who initiated `pendingUserLevel`; sync-originated targets never keep a user level or defer across fallback.
    var pendingUserOrigin: ChangeOrigin?
    /// A user-originated pending request that fell back to software dimming when DDC discovery timed out (and any
    /// later user changes while still waiting for the late scan). Restored as `pendingUserLevel` if late DDC
    /// discovery finds a channel, so the probe writes it in the monitor's range instead of dropping it.
    var deferredSoftwareLevel: Double?
    /// When `deferredSoftwareLevel` was requested (kept if late DDC discovery restores it as `pendingUserLevel`).
    var deferredSoftwareLevelAt: Date?
    /// Combined brightness currently applied (differs from `target` while animating).
    var current: Double = 1
    /// The hardware level is known (read back or successfully written).
    var hardwareKnown = false
    var xdrBoost: Double = 1
    var maxXDRBoost: Double = 1

    // MARK: Output bookkeeping
    var lastSoftwareSent: Double = 1
    var lastNativeSent: Double?
    var lastNativeSentAt = Date.distantPast
    /// Raw DDC brightness the model wants; flushed through `ddcThrottler`.
    var desiredDDCRaw: UInt16?
    /// Last raw value written (or read back) per VCP code; used to skip redundant writes during a gesture.
    var lastRawSent: [VCPCode: UInt16] = [:]
    var lastRawSentAt: [VCPCode: Date] = [:]
    /// Limits DDC brightness writes to ~12/s (animations, slider drags).
    let ddcThrottler = Throttler(interval: 1.0 / 12.0)

    // MARK: DDC extras
    var ddcBrightnessMax: UInt16?
    var ddcContrastMax: UInt16?
    var ddcVolumeMax: UInt16?
    var contrast: Double?
    var volume: Double?
    var isMuted: Bool?
    /// The monitor implements VCP 0x8D; otherwise mute is emulated with volume 0.
    var muteSupported = false
    /// Volume to restore when an emulated mute ends.
    var volumeBeforeMute: Double?
    var inputSource: UInt16?

    // MARK: Coordination
    var refreshToken = 0
    /// Token of the refresh whose DDC probe is in flight.
    var probeToken: Int?
    /// Incremented on every user change; async reads started before a change are discarded.
    var userGeneration = 0
    var lastUserChange = Date.distantPast
    var lastExtrasChange = Date.distantPast
    var pendingRestore = false
    var readInFlight = false
    /// A native re-read was requested while a read was in flight (that read may predate the change): read once more.
    var rereadRequested = false
    /// A quick extra native read is scheduled (changes come in bursts).
    var followUpReadScheduled = false
    var lastError: String?
    var publishedState: DisplayControlState?

    // MARK: Persistence
    let saveDebouncer = Debouncer(delay: 1.0)
    var dirtyBrightness = false
    var dirtyContrast = false
    var dirtyVolume = false

    init(id: DisplayID, key: DisplayKey, kind: DisplayKind) {
        self.id = id
        self.key = key
        self.kind = kind
    }

    func update(from info: DisplayInfo) {
        key = info.key
        kind = info.kind
    }

    /// A real panel (DisplayServices / DDC may apply). Virtual, AirPlay and Sidecar displays are software-only.
    var isPhysical: Bool { kind == .builtIn || kind == .external || kind == .unknown }
    var isBuiltIn: Bool { kind == .builtIn }
    var usesHardware: Bool { backend == .native || backend == .ddc }
    /// Brightness requests are honored (DisplayControlState.canControlBrightness): a backend is chosen, or it is still
    /// being discovered.
    var acceptsBrightness: Bool { backend != .none || awaitingDDC }
    /// Brightness requests are kept in `pendingUserLevel` instead of applied: the backend is not chosen yet, or a
    /// request kept during that wait now waits for the first DDC probe, which reports the monitor's raw range.
    var defersBrightness: Bool { awaitingDDC || pendingUserLevel != nil }
    var supportsXDR: Bool { maxXDRBoost > 1.01 }
    var probeInFlight: Bool { probeToken != nil }
    /// A silent channel waits for its confirming probe (only meaningful when Hardware is not forced).
    var ddcSilenceUnconfirmed: Bool { ddcSilentSince != nil && !ddcSilent }

    /// 0...1 = brightness, 1...2 = XDR boost range (same formula as DisplayControlState.unifiedLevel).
    var unifiedLevel: Double {
        guard supportsXDR, xdrBoost > 1.0001 else { return target }
        return 1 + (xdrBoost - 1) / (maxXDRBoost - 1)
    }

    func userActive(within seconds: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastUserChange) < seconds
    }

    func extrasActive(within seconds: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastExtrasChange) < seconds
    }

    /// Forgets everything learned over DDC (channel lost or DDC disabled).
    func resetDDCState() {
        ddcProbed = false
        ddcReadable = false
        ddcSilentSince = nil
        ddcSilent = false
        ddcRecheck?.cancel()
        ddcRecheck = nil
        ddcWriteFailures = 0
        ddcBrightnessMax = nil
        ddcContrastMax = nil
        ddcVolumeMax = nil
        contrast = nil
        volume = nil
        isMuted = nil
        muteSupported = false
        volumeBeforeMute = nil
        inputSource = nil
        desiredDDCRaw = nil
        lastRawSent.removeAll()
        lastRawSentAt.removeAll()
        probeToken = nil
    }

    /// Records a raw value known to be in the monitor (written or read back).
    func noteRaw(_ value: UInt16, for code: VCPCode) {
        lastRawSent[code] = value
        lastRawSentAt[code] = Date()
    }

    /// True when `value` was sent/read for `code` within `window` seconds (a repeat would be redundant).
    /// Outside the window identical values are sent again: the monitor's own buttons may have changed it.
    func isRedundant(_ value: UInt16, for code: VCPCode, window: TimeInterval) -> Bool {
        guard lastRawSent[code] == value, let at = lastRawSentAt[code] else { return false }
        return Date().timeIntervalSince(at) < window
    }
}

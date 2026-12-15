import Foundation

// MARK: - DDC / MCCS

/// MCCS VCP feature code.
public struct VCPCode: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public init(_ rawValue: UInt8) { self.rawValue = rawValue }

    public static let restoreFactoryDefaults = VCPCode(0x04)
    public static let restoreFactoryBrightnessContrast = VCPCode(0x05)
    public static let restoreFactoryColor = VCPCode(0x08)
    public static let colorTemperatureRequest = VCPCode(0x0C)
    public static let brightness = VCPCode(0x10)
    public static let contrast = VCPCode(0x12)
    public static let colorPresetSelect = VCPCode(0x14)
    public static let redGain = VCPCode(0x16)
    public static let greenGain = VCPCode(0x18)
    public static let blueGain = VCPCode(0x1A)
    public static let inputSource = VCPCode(0x60)
    public static let audioVolume = VCPCode(0x62)
    public static let redBlackLevel = VCPCode(0x6C)
    public static let greenBlackLevel = VCPCode(0x6E)
    public static let blueBlackLevel = VCPCode(0x70)
    public static let sharpness = VCPCode(0x87)
    public static let audioMute = VCPCode(0x8D)
    public static let osdLanguage = VCPCode(0xCC)
    public static let powerMode = VCPCode(0xD6)
    public static let displayMode = VCPCode(0xDC)
    public static let versionInfo = VCPCode(0xDF)

    /// Codes shown in the "advanced DDC" UI.
    public static let known: [VCPCode] = [
        .brightness, .contrast, .audioVolume, .audioMute, .inputSource, .powerMode, .colorPresetSelect,
        .redGain, .greenGain, .blueGain, .redBlackLevel, .greenBlackLevel, .blueBlackLevel, .sharpness,
        .colorTemperatureRequest, .displayMode, .osdLanguage, .versionInfo,
        .restoreFactoryDefaults, .restoreFactoryBrightnessContrast, .restoreFactoryColor,
    ]

    public var name: String {
        switch rawValue {
        case 0x04: return "Restore Factory Defaults"
        case 0x05: return "Restore Brightness/Contrast"
        case 0x08: return "Restore Factory Color"
        case 0x0C: return "Color Temperature"
        case 0x10: return "Brightness"
        case 0x12: return "Contrast"
        case 0x14: return "Color Preset"
        case 0x16: return "Red Gain"
        case 0x18: return "Green Gain"
        case 0x1A: return "Blue Gain"
        case 0x60: return "Input Source"
        case 0x62: return "Volume"
        case 0x6C: return "Red Black Level"
        case 0x6E: return "Green Black Level"
        case 0x70: return "Blue Black Level"
        case 0x87: return "Sharpness"
        case 0x8D: return "Mute"
        case 0xCC: return "OSD Language"
        case 0xD6: return "Power Mode"
        case 0xDC: return "Picture Mode"
        case 0xDF: return "VCP Version"
        default: return String(format: "VCP 0x%02X", rawValue)
        }
    }

    public var description: String { String(format: "0x%02X (%@)", rawValue, name) }
}

/// Reply of a DDC "Get VCP Feature" request.
public struct VCPValue: Hashable, Codable, Sendable {
    public var current: UInt16
    public var max: UInt16
    public init(current: UInt16, max: UInt16) {
        self.current = current
        self.max = max
    }
    /// current/max in 0...1 (0 when max is 0).
    public var normalized: Double { max > 0 ? min(1, Double(current) / Double(max)) : 0 }
}

public enum DDCError: Error, Equatable, Sendable, LocalizedError {
    case notSupported
    case noService
    case writeFailed(Int32)
    case readFailed(Int32)
    case invalidReply
    case unsupportedCode
    case timeout

    public var errorDescription: String? {
        switch self {
        case .notSupported: return "DDC/CI is not supported on this display."
        case .noService: return "No DDC channel was found for this display."
        case .writeFailed(let c): return "DDC write failed (\(c))."
        case .readFailed(let c): return "DDC read failed (\(c))."
        case .invalidReply: return "The display sent an invalid DDC reply."
        case .unsupportedCode: return "The display does not support this control."
        case .timeout: return "The display did not answer in time."
        }
    }
}

/// Result of probing a display's DDC capabilities.
public struct DDCProbeResult: Hashable, Sendable {
    public var brightness: VCPValue?
    public var contrast: VCPValue?
    public var volume: VCPValue?
    public var mute: VCPValue?
    public var inputSource: VCPValue?
    public var powerMode: VCPValue?
    /// True when at least one write is expected to work even if reads failed (some displays are write-only).
    public var assumedWritable: Bool

    public init(brightness: VCPValue? = nil, contrast: VCPValue? = nil, volume: VCPValue? = nil, mute: VCPValue? = nil,
                inputSource: VCPValue? = nil, powerMode: VCPValue? = nil, assumedWritable: Bool = false) {
        self.brightness = brightness
        self.contrast = contrast
        self.volume = volume
        self.mute = mute
        self.inputSource = inputSource
        self.powerMode = powerMode
        self.assumedWritable = assumedWritable
    }

    public var isReadable: Bool { brightness != nil || contrast != nil || volume != nil }
}

/// MCCS input source values (VCP 0x60). Monitors often use vendor-specific values too.
public enum DDCInputSource: UInt16, CaseIterable, Codable, Sendable, Identifiable {
    case vga1 = 0x01, vga2 = 0x02, dvi1 = 0x03, dvi2 = 0x04
    case composite1 = 0x05, composite2 = 0x06, sVideo1 = 0x07, sVideo2 = 0x08
    case tuner1 = 0x09, tuner2 = 0x0A, tuner3 = 0x0B
    case component1 = 0x0C, component2 = 0x0D, component3 = 0x0E
    case displayPort1 = 0x0F, displayPort2 = 0x10, hdmi1 = 0x11, hdmi2 = 0x12
    case usbC = 0x1B

    public var id: UInt16 { rawValue }

    public var name: String {
        switch self {
        case .vga1: return "VGA 1"
        case .vga2: return "VGA 2"
        case .dvi1: return "DVI 1"
        case .dvi2: return "DVI 2"
        case .composite1: return "Composite 1"
        case .composite2: return "Composite 2"
        case .sVideo1: return "S-Video 1"
        case .sVideo2: return "S-Video 2"
        case .tuner1: return "Tuner 1"
        case .tuner2: return "Tuner 2"
        case .tuner3: return "Tuner 3"
        case .component1: return "Component 1"
        case .component2: return "Component 2"
        case .component3: return "Component 3"
        case .displayPort1: return "DisplayPort 1"
        case .displayPort2: return "DisplayPort 2"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        case .usbC: return "USB-C"
        }
    }

    public static func name(for raw: UInt16) -> String {
        DDCInputSource(rawValue: raw)?.name ?? String(format: "Input 0x%02X", raw)
    }
}

/// VCP 0xD6 values.
public enum DDCPowerMode: UInt16, CaseIterable, Codable, Sendable {
    case on = 0x01, standby = 0x02, suspend = 0x03, off = 0x04, hardOff = 0x05
    public var name: String {
        switch self {
        case .on: return "On"
        case .standby: return "Standby"
        case .suspend: return "Suspend"
        case .off: return "Off (DPM)"
        case .hardOff: return "Off (Hard)"
        }
    }
}

// MARK: - Brightness

/// How brightness is actually applied to a display.
public enum BrightnessBackend: String, Codable, Sendable, CaseIterable {
    /// DisplayServices (built-in panels, Apple Studio/Pro Display XDR, LG UltraFine).
    case native
    /// DDC/CI hardware backlight control.
    case ddc
    /// Gamma-table (or overlay) dimming.
    case software
    /// No control possible.
    case none

    public var label: String {
        switch self {
        case .native: return "Native"
        case .ddc: return "Hardware (DDC)"
        case .software: return "Software"
        case .none: return "Unavailable"
        }
    }
}

/// User preference per display.
public enum BrightnessBackendPreference: String, Codable, Sendable, CaseIterable, Identifiable {
    case automatic, native, hardware, software, disabled
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .native: return "Native (Apple)"
        case .hardware: return "Hardware (DDC)"
        case .software: return "Software"
        case .disabled: return "Disabled"
        }
    }
}

public enum SoftwareDimmingMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Gamma tables (affects screenshots/recordings? no — only the panel output). Not available on some virtual/AirPlay displays.
    case gamma
    /// Translucent black overlay window (works everywhere, cursor stays bright).
    case overlay
    public var id: String { rawValue }
    public var label: String { self == .gamma ? "Gamma table" : "Overlay" }
}

public enum XDRUpscalingMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Full-screen EDR overlay with multiply compositing (BrightIntosh-style).
    case overlay
    /// Tiny EDR trigger window + gamma table scaled above 1.0.
    case gamma
    public var id: String { rawValue }
    public var label: String { self == .overlay ? "EDR overlay" : "EDR + gamma" }
}

/// Live control state of a display, published in AppState.controls by BrightnessServicing.
public struct DisplayControlState: Hashable, Sendable {
    public var backend: BrightnessBackend
    /// Combined brightness 0...1 (hardware + software as one value).
    public var brightness: Double
    /// Current XDR/HDR boost factor (1 = off).
    public var xdrBoost: Double
    /// Maximum XDR/HDR boost factor for this display (1 = unsupported).
    public var maxXDRBoost: Double
    /// Hardware part (DDC or native) 0...1, nil if not applicable.
    public var hardwareBrightness: Double?
    /// Software dimming factor 0...1 (1 = not dimmed).
    public var softwareBrightness: Double
    /// DDC contrast 0...1, nil if unsupported.
    public var contrast: Double?
    /// DDC volume 0...1, nil if unsupported.
    public var volume: Double?
    public var isMuted: Bool?
    public var supportsDDC: Bool
    public var ddcReadable: Bool
    public var inputSource: UInt16?
    /// Raw DDC maxima (for advanced UI).
    public var ddcMaxBrightness: UInt16?
    public var lastError: String?
    /// Ekran is still actively resolving this display's brightness control or initial hardware level, or holding a
    /// queued brightness request: waiting for DDC discovery (`backend == .none`), waiting to apply
    /// `pendingBrightness` (e.g. for the first DDC probe's raw range), or running the initial DDC probe,
    /// silence-confirmation window, or native brightness query before a level is established. Becomes false once
    /// settled — including settled write-only DDC monitors and unreadable native panels whose `hardwareBrightness`
    /// remains nil until written. Use `canControlBrightness` (or BrightnessServicing.canControlBrightness(for:)) to
    /// decide whether brightness can be offered, and `backend == .none && isPending` when checking whether the
    /// backend itself is still undiscovered.
    public var isPending: Bool
    /// Brightness explicitly requested while it could not be applied yet (awaiting DDC discovery or the first DDC
    /// probe); nil when no pending request is queued and `brightness` is only the saved or current level.
    public var pendingBrightness: Double?

    public init(backend: BrightnessBackend = .none, brightness: Double = 1, xdrBoost: Double = 1, maxXDRBoost: Double = 1,
                hardwareBrightness: Double? = nil, softwareBrightness: Double = 1, contrast: Double? = nil,
                volume: Double? = nil, isMuted: Bool? = nil, supportsDDC: Bool = false, ddcReadable: Bool = false,
                inputSource: UInt16? = nil, ddcMaxBrightness: UInt16? = nil, lastError: String? = nil,
                isPending: Bool = false, pendingBrightness: Double? = nil) {
        self.isPending = isPending
        self.pendingBrightness = pendingBrightness
        self.backend = backend
        self.brightness = brightness
        self.xdrBoost = xdrBoost
        self.maxXDRBoost = maxXDRBoost
        self.hardwareBrightness = hardwareBrightness
        self.softwareBrightness = softwareBrightness
        self.contrast = contrast
        self.volume = volume
        self.isMuted = isMuted
        self.supportsDDC = supportsDDC
        self.ddcReadable = ddcReadable
        self.inputSource = inputSource
        self.ddcMaxBrightness = ddcMaxBrightness
        self.lastError = lastError
    }

    public var supportsXDR: Bool { maxXDRBoost > 1.01 }

    /// True when brightness requests are honored: a backend is resolved, or it is still being discovered
    /// (`backend == .none && isPending`).
    public var canControlBrightness: Bool { backend != .none || isPending }

    /// Unified level used by sliders and keys: 0...1 = brightness, 1...2 = XDR range (only if supportsXDR).
    public var unifiedLevel: Double {
        guard supportsXDR, xdrBoost > 1.0001 else { return brightness }
        return 1 + (xdrBoost - 1) / (maxXDRBoost - 1)
    }
}

// MARK: - Color

/// User color adjustments applied with gamma tables (per display, persisted in DisplaySettings).
public struct ColorAdjustment: Codable, Hashable, Sendable {
    /// 0.5 ... 1.5 (1 = neutral). Scales around mid-grey.
    public var contrast: Double
    /// Gamma exponent multiplier 0.3 ... 3.0 (1 = neutral; >1 darker mid-tones).
    public var gamma: Double
    /// Channel gains 0 ... 1 (1 = neutral).
    public var redGain: Double
    public var greenGain: Double
    public var blueGain: Double
    /// White point in Kelvin, 1900 ... 10000 (6500 = neutral).
    public var temperature: Double
    /// Black level lift 0 ... 0.3 (0 = neutral).
    public var blackLevel: Double
    public var invert: Bool

    public init(contrast: Double = 1, gamma: Double = 1, redGain: Double = 1, greenGain: Double = 1, blueGain: Double = 1,
                temperature: Double = 6500, blackLevel: Double = 0, invert: Bool = false) {
        self.contrast = contrast
        self.gamma = gamma
        self.redGain = redGain
        self.greenGain = greenGain
        self.blueGain = blueGain
        self.temperature = temperature
        self.blackLevel = blackLevel
        self.invert = invert
    }

    public static let identity = ColorAdjustment()

    public var isIdentity: Bool {
        abs(contrast - 1) < 0.001 && abs(gamma - 1) < 0.001 && abs(redGain - 1) < 0.001 && abs(greenGain - 1) < 0.001
            && abs(blueGain - 1) < 0.001 && abs(temperature - 6500) < 1 && blackLevel < 0.001 && !invert
    }

    /// RGB multipliers (0...1) for a color temperature in Kelvin (Tanner Helland approximation), normalized so 6500K = (1,1,1).
    public static func rgbMultipliers(forKelvin kelvin: Double) -> (r: Double, g: Double, b: Double) {
        func raw(_ k: Double) -> (Double, Double, Double) {
            let t = max(1000, min(40000, k)) / 100
            var r: Double, g: Double, b: Double
            if t <= 66 {
                r = 255
                g = 99.4708025861 * log(t) - 161.1195681661
                b = t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307
            } else {
                r = 329.698727446 * pow(t - 60, -0.1332047592)
                g = 288.1221695283 * pow(t - 60, -0.0755148492)
                b = 255
            }
            return (max(0, min(255, r)) / 255, max(0, min(255, g)) / 255, max(0, min(255, b)) / 255)
        }
        let ref = raw(6500)
        let v = raw(kelvin)
        let r = v.0 / max(ref.0, 0.001), g = v.1 / max(ref.1, 0.001), b = v.2 / max(ref.2, 0.001)
        let m = max(r, g, b, 1)
        return (r / m, g / m, b / m)
    }
}

public struct ColorProfileInfo: Identifiable, Hashable, Codable, Sendable {
    public var name: String
    public var path: String
    public var colorSpace: String?
    public var isSystem: Bool
    public var id: String { path }

    public init(name: String, path: String, colorSpace: String? = nil, isSystem: Bool = false) {
        self.name = name
        self.path = path
        self.colorSpace = colorSpace
        self.isSystem = isSystem
    }
}

// MARK: - OSD

public enum OSDKind: Hashable, Sendable {
    case brightness
    case xdr
    case contrast
    case volume
    case muted
    case custom(symbol: String)

    public var symbolName: String {
        switch self {
        case .brightness: return "sun.max.fill"
        case .xdr: return "sun.max.trianglebadge.exclamationmark.fill"
        case .contrast: return "circle.lefthalf.filled"
        case .volume: return "speaker.wave.2.fill"
        case .muted: return "speaker.slash.fill"
        case .custom(let s): return s
        }
    }
}

public enum OSDStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case custom, native, none
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .custom: return "Ekran HUD"
        case .native: return "macOS native"
        case .none: return "None"
        }
    }
}

public enum OSDPosition: String, Codable, Sendable, CaseIterable, Identifiable {
    case bottomCenter, center, topCenter, topRight, bottomRight
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .bottomCenter: return "Bottom"
        case .center: return "Center"
        case .topCenter: return "Top"
        case .topRight: return "Top right"
        case .bottomRight: return "Bottom right"
        }
    }
}

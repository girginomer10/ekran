import Foundation
import CoreGraphics

/// CoreGraphics display identifier. Changes across reconnects/reboots — persist `DisplayKey` instead.
public typealias DisplayID = CGDirectDisplayID

// MARK: - DisplayKey

/// Stable identity of a display across reconnects and reboots.
/// Built by `DisplayKey.make(for:)` from the ColorSync display UUID (CGDisplayCreateUUIDFromDisplayID);
/// falls back to "v<vendor>-p<product>-s<serial>".
public struct DisplayKey: Hashable, Codable, RawRepresentable, CustomStringConvertible, Comparable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
    public static func < (lhs: DisplayKey, rhs: DisplayKey) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

extension DisplayKey: CodingKeyRepresentable {
    public var codingKey: CodingKey { AnyCodingKey(stringValue: rawValue) }
    public init?<T: CodingKey>(codingKey: T) { self.rawValue = codingKey.stringValue }
}

/// Generic string coding key (used for dictionaries keyed by DisplayKey / UUID).
public struct AnyCodingKey: CodingKey {
    public var stringValue: String
    public var intValue: Int?
    public init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    public init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

// MARK: - DisplayKind

public enum DisplayKind: String, Codable, Sendable, CaseIterable {
    case builtIn
    case external
    case virtual
    case sidecar
    case airPlay
    case unknown

    public var label: String {
        switch self {
        case .builtIn: return "Built-in"
        case .external: return "External"
        case .virtual: return "Virtual"
        case .sidecar: return "Sidecar"
        case .airPlay: return "AirPlay"
        case .unknown: return "Display"
        }
    }

    /// SF Symbol name representing the kind.
    public var symbolName: String {
        switch self {
        case .builtIn: return "laptopcomputer"
        case .external: return "display"
        case .virtual: return "rectangle.dashed"
        case .sidecar: return "ipad.landscape"
        case .airPlay: return "airplayvideo"
        case .unknown: return "display"
        }
    }
}

// MARK: - DisplayMode

/// One display mode. Width/height are in POINTS; pixelWidth/pixelHeight are the backing pixels.
public struct DisplayMode: Hashable, Codable, Identifiable, Sendable {
    /// CGDisplayModeGetIODisplayModeID == CGS mode number == MonitorPanel modeNumber (verified identical).
    public var modeID: Int32
    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Hz; 0 when unknown (some built-in panels report 0).
    public var refreshRate: Double
    public var isNative: Bool
    public var isDefault: Bool
    public var isUsableForDesktopGUI: Bool
    /// Only reachable through private APIs (not listed by CGDisplayCopyAllDisplayModes).
    public var isHidden: Bool
    public var isVRR: Bool
    public var isProMotion: Bool
    public var bitDepth: Int?
    /// On a notched built-in panel: this mode leaves out the notch area (its aspect ratio is 16:10 or wider while
    /// the native panel is taller), so the menu bar sits below the camera housing.
    public var isBelowNotch: Bool

    public init(modeID: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double,
                isNative: Bool = false, isDefault: Bool = false, isUsableForDesktopGUI: Bool = true,
                isHidden: Bool = false, isVRR: Bool = false, isProMotion: Bool = false, bitDepth: Int? = nil,
                isBelowNotch: Bool = false) {
        self.isBelowNotch = isBelowNotch
        self.modeID = modeID
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isNative = isNative
        self.isDefault = isDefault
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
        self.isHidden = isHidden
        self.isVRR = isVRR
        self.isProMotion = isProMotion
        self.bitDepth = bitDepth
    }

    public var id: String { "\(modeID)-\(width)x\(height)-\(pixelWidth)x\(pixelHeight)@\(refreshRate)" }
    public var isHiDPI: Bool { pixelWidth > width }
    public var scale: Double { width > 0 ? Double(pixelWidth) / Double(width) : 1 }
    /// Resolution identity independent of refresh rate, e.g. "1920x1080h" (h = HiDPI). Used for favorites.
    public var resolutionKey: String { "\(width)x\(height)\(isHiDPI ? "h" : "")" }
    public var resolutionLabel: String { "\(width) × \(height)" }
    public var refreshLabel: String {
        guard refreshRate > 0 else { return "—" }
        let rounded = refreshRate.rounded()
        return abs(refreshRate - rounded) < 0.05 ? "\(Int(rounded)) Hz" : String(format: "%.2f Hz", refreshRate)
    }
    public var aspectRatio: Double { height > 0 ? Double(width) / Double(height) : 0 }
    /// "16:9", "16:10", "21:9"… (approximate, for grouping).
    public var aspectRatioLabel: String { AspectRatio.label(width: width, height: height) }
    public var spec: DisplayModeSpec { DisplayModeSpec(width: width, height: height, hiDPI: isHiDPI, refreshRate: refreshRate > 0 ? refreshRate : nil) }
}

/// A persistable description of a mode (mode IDs are not stable across machines/connections).
public struct DisplayModeSpec: Hashable, Codable, Sendable {
    public var width: Int
    public var height: Int
    public var hiDPI: Bool
    public var refreshRate: Double?

    public init(width: Int, height: Int, hiDPI: Bool, refreshRate: Double? = nil) {
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
    }

    public func matches(_ mode: DisplayMode) -> Bool {
        guard mode.width == width, mode.height == height, mode.isHiDPI == hiDPI else { return false }
        if let r = refreshRate, r > 0, mode.refreshRate > 0 { return abs(mode.refreshRate - r) < 0.6 }
        return true
    }

    /// Best match from a list: exact refresh first, otherwise highest refresh at the same resolution.
    public func bestMatch(in modes: [DisplayMode]) -> DisplayMode? {
        if let exact = modes.first(where: matches) { return exact }
        return modes
            .filter { $0.width == width && $0.height == height && $0.isHiDPI == hiDPI }
            .max { $0.refreshRate < $1.refreshRate }
    }

    public var label: String {
        var s = "\(width) × \(height)\(hiDPI ? " HiDPI" : "")"
        if let r = refreshRate, r > 0 { s += " @ \(Int(r.rounded())) Hz" }
        return s
    }
}

public enum AspectRatio {
    /// Approximate aspect ratio label for grouping resolutions.
    public static func label(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "?" }
        let ratio = Double(width) / Double(height)
        let known: [(String, Double)] = [
            ("32:9", 32.0 / 9), ("21:9", 64.0 / 27), ("2:1", 2.0), ("16:9", 16.0 / 9), ("16:10", 1.6),
            ("3:2", 1.5), ("4:3", 4.0 / 3), ("5:4", 1.25), ("1:1", 1.0),
            ("9:16", 9.0 / 16), ("10:16", 10.0 / 16), ("3:4", 3.0 / 4),
        ]
        if let best = known.min(by: { abs($0.1 - ratio) < abs($1.1 - ratio) }), abs(best.1 - ratio) / ratio < 0.02 {
            return best.0
        }
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = gcd(width, height)
        return "\(width / g):\(height / g)"
    }
}

// MARK: - DisplayInfo

/// Snapshot of one online display, produced by DisplayServicing and published in AppState.displays.
public struct DisplayInfo: Identifiable, Hashable, Sendable {
    public var id: DisplayID
    public var key: DisplayKey
    /// Product name from the system (NOT the user alias; use AppState.displayName(_:) for UI).
    public var name: String
    public var kind: DisplayKind
    public var vendorID: UInt32
    public var productID: UInt32
    public var serialNumber: UInt32
    public var isMain: Bool
    public var isActive: Bool
    public var isAsleep: Bool
    /// Part of a mirror set (either master or mirror).
    public var isInMirrorSet: Bool
    /// The display this one mirrors (nil if it is not a mirror).
    public var mirrorMaster: DisplayID?
    /// Global bounds in points (CoreGraphics coordinates: origin at top-left of the main display, y down).
    public var bounds: CGRect
    public var currentMode: DisplayMode?
    /// 0, 90, 180 or 270.
    public var rotation: Int
    public var canRotate: Bool
    public var physicalSizeMM: CGSize
    public var supportsHDR: Bool
    public var isHDREnabled: Bool
    /// NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue (1 = SDR only).
    public var edrHeadroom: Double
    /// MacBook notch (NSScreen.safeAreaInsets.top > 0).
    public var hasNotch: Bool
    /// Created by this app's VirtualScreenServicing.
    public var isOwnVirtual: Bool
    /// "Built-in", "HDMI", "DisplayPort", "Thunderbolt", "USB-C", "AirPlay", "Virtual", "Sidecar"… or nil.
    public var transport: String?
    public var manufactureYear: Int?
    public var manufactureWeek: Int?
    public var supportsUnderscan: Bool
    public var hasXDRPresets: Bool

    public init(id: DisplayID, key: DisplayKey, name: String, kind: DisplayKind, vendorID: UInt32 = 0, productID: UInt32 = 0,
                serialNumber: UInt32 = 0, isMain: Bool = false, isActive: Bool = true, isAsleep: Bool = false,
                isInMirrorSet: Bool = false, mirrorMaster: DisplayID? = nil, bounds: CGRect = .zero,
                currentMode: DisplayMode? = nil, rotation: Int = 0, canRotate: Bool = false, physicalSizeMM: CGSize = .zero,
                supportsHDR: Bool = false, isHDREnabled: Bool = false, edrHeadroom: Double = 1, hasNotch: Bool = false,
                isOwnVirtual: Bool = false, transport: String? = nil, manufactureYear: Int? = nil, manufactureWeek: Int? = nil,
                supportsUnderscan: Bool = false, hasXDRPresets: Bool = false) {
        self.id = id
        self.key = key
        self.name = name
        self.kind = kind
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.isMain = isMain
        self.isActive = isActive
        self.isAsleep = isAsleep
        self.isInMirrorSet = isInMirrorSet
        self.mirrorMaster = mirrorMaster
        self.bounds = bounds
        self.currentMode = currentMode
        self.rotation = rotation
        self.canRotate = canRotate
        self.physicalSizeMM = physicalSizeMM
        self.supportsHDR = supportsHDR
        self.isHDREnabled = isHDREnabled
        self.edrHeadroom = edrHeadroom
        self.hasNotch = hasNotch
        self.isOwnVirtual = isOwnVirtual
        self.transport = transport
        self.manufactureYear = manufactureYear
        self.manufactureWeek = manufactureWeek
        self.supportsUnderscan = supportsUnderscan
        self.hasXDRPresets = hasXDRPresets
    }

    public var isBuiltIn: Bool { kind == .builtIn }
    public var isVirtual: Bool { kind == .virtual }
    public var isMirror: Bool { mirrorMaster != nil }
    /// Diagonal in inches computed from the physical size (nil if unknown).
    public var diagonalInches: Double? {
        guard physicalSizeMM.width > 0, physicalSizeMM.height > 0 else { return nil }
        return (physicalSizeMM.width * physicalSizeMM.width + physicalSizeMM.height * physicalSizeMM.height).squareRoot() / 25.4
    }
}

/// A display this app soft-disconnected (CGSConfigureDisplayEnabled false). Persisted so it can be
/// reconnected after a crash/relaunch.
public struct DisconnectedDisplay: Identifiable, Hashable, Codable, Sendable {
    public var id: DisplayID
    public var key: DisplayKey
    public var name: String
    public var disconnectedAt: Date

    public init(id: DisplayID, key: DisplayKey, name: String, disconnectedAt: Date = Date()) {
        self.id = id
        self.key = key
        self.name = name
        self.disconnectedAt = disconnectedAt
    }
}

/// Emitted on AppEvents.displaysChanged after DisplayServicing refreshes (main thread).
public struct DisplayChange: Sendable {
    public var added: [DisplayInfo]
    public var removed: [DisplayInfo]
    public var current: [DisplayInfo]

    public init(added: [DisplayInfo], removed: [DisplayInfo], current: [DisplayInfo]) {
        self.added = added
        self.removed = removed
        self.current = current
    }

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty }
}

/// Reference preset (XDR / Apple displays), from MonitorPanel.
public struct DisplayPresetInfo: Identifiable, Hashable, Sendable {
    public var id: Int
    public var name: String
    public var detail: String?
    public var group: Int
    public var isActive: Bool
    public var isValid: Bool

    public init(id: Int, name: String, detail: String? = nil, group: Int = 0, isActive: Bool = false, isValid: Bool = true) {
        self.id = id
        self.name = name
        self.detail = detail
        self.group = group
        self.isActive = isActive
        self.isValid = isValid
    }
}

public struct SidecarDeviceInfo: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var model: String?
    public var isConnected: Bool

    public init(id: String, name: String, model: String? = nil, isConnected: Bool = false) {
        self.id = id
        self.name = name
        self.model = model
        self.isConnected = isConnected
    }
}

/// Parsed EDID (base block + display descriptors).
public struct EDIDInfo: Hashable, Sendable {
    public var manufacturerID: String
    public var productCode: UInt16
    public var serialNumber: UInt32
    public var week: Int
    public var year: Int
    public var version: String
    public var isDigital: Bool
    public var maxHorizontalSizeCM: Int
    public var maxVerticalSizeCM: Int
    public var gamma: Double?
    public var monitorName: String?
    public var monitorSerial: String?
    public var preferredTiming: String?
    public var extensionCount: Int
    public var raw: Data

    public init(manufacturerID: String, productCode: UInt16, serialNumber: UInt32, week: Int, year: Int, version: String,
                isDigital: Bool, maxHorizontalSizeCM: Int, maxVerticalSizeCM: Int, gamma: Double?, monitorName: String?,
                monitorSerial: String?, preferredTiming: String?, extensionCount: Int, raw: Data) {
        self.manufacturerID = manufacturerID
        self.productCode = productCode
        self.serialNumber = serialNumber
        self.week = week
        self.year = year
        self.version = version
        self.isDigital = isDigital
        self.maxHorizontalSizeCM = maxHorizontalSizeCM
        self.maxVerticalSizeCM = maxVerticalSizeCM
        self.gamma = gamma
        self.monitorName = monitorName
        self.monitorSerial = monitorSerial
        self.preferredTiming = preferredTiming
        self.extensionCount = extensionCount
        self.raw = raw
    }

    public var hexDump: String {
        raw.enumerated().map { i, b in String(format: "%02X", b) + ((i + 1) % 16 == 0 ? "\n" : " ") }.joined()
    }
}

/// A label/value row for info panes.
public struct InfoRow: Hashable, Identifiable, Sendable {
    public var label: String
    public var value: String
    public var id: String { label }
    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

// MARK: - Tentative (unconfirmed) mode changes

/// How DisplayServicing.setMode treats a risky mode (hidden, or not usable for the desktop GUI).
public enum ModeConfirmation: String, Codable, Sendable {
    /// Risky modes are applied for the session only; the display service shows a "Keep this resolution?" panel and
    /// reverts after `ModeConfirmation.timeout` unless the change is confirmed. Safe modes apply permanently.
    case automatic
    /// Apply permanently right away (the caller confirmed already, e.g. `ekran set --resolution=… --keep`, or a
    /// preset/protection restore of a mode the user kept before).
    case never

    /// Seconds before an unconfirmed risky mode is reverted.
    public static let timeout: TimeInterval = 15
}

/// A risky mode change waiting for confirmation (published in AppState.pendingModeChanges by the display service).
public struct PendingModeChange: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var displayID: DisplayID
    public var displayKey: DisplayKey
    /// The mode that will be restored on revert (nil if unknown).
    public var previous: DisplayModeSpec?
    public var applied: DisplayModeSpec
    /// When the automatic revert happens.
    public var deadline: Date

    public init(id: UUID = UUID(), displayID: DisplayID, displayKey: DisplayKey, previous: DisplayModeSpec?,
                applied: DisplayModeSpec, deadline: Date) {
        self.id = id
        self.displayID = displayID
        self.displayKey = displayKey
        self.previous = previous
        self.applied = applied
        self.deadline = deadline
    }
}

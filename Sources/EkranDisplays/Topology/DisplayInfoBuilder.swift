import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

/// Raw per-display data captured during a refresh (kept for info rows, EDID lookup and cheap queries).
struct DisplayExtras {
    /// CoreDisplay_DisplayCreateInfoDictionary.
    var coreDisplay: [String: Any]
    /// EKMPCopyDisplayProperties (empty when MonitorPanel does not know the display).
    var monitorPanel: [String: Any]
    var framebuffer: FramebufferInfo?
    /// NSScreen depth (bits per sample) of the current framebuffer, nil without an NSScreen.
    var bitsPerSample: Int?

    var ioLocation: String? { Value.string(coreDisplay["IODisplayLocation"]) }
}

/// Builds `DisplayInfo` snapshots. Must run on the main thread (NSScreen, MonitorPanel data passed in).
///
/// Only build online displays: CoreGraphics answers queries about an unknown display ID with sentinel values
/// (boolean queries return -1, vendor/model/serial 0xFFFFFFFF, no UUID). Booleans are therefore tested with `== 1`
/// and a mirror master is only accepted when it is online.
enum DisplayInfoBuilder {
    struct Input {
        var id: DisplayID
        var coreDisplay: [String: Any]
        var monitorPanel: [String: Any]
        var framebuffer: FramebufferInfo?
        var screen: NSScreen?
        var currentMode: DisplayMode?
        var isOwnVirtual: Bool
        /// The online display list of this refresh.
        var online: Set<DisplayID>
        /// A built-in panel with a camera notch (from its native mode; see ModeSet.isNotchedPanel).
        var isNotchedPanel: Bool
    }

    static func build(_ input: Input) -> DisplayInfo {
        let id = input.id
        let cd = input.coreDisplay
        let mp = input.monitorPanel
        let builtIn = CGDisplayIsBuiltin(id) == 1
        let vendor = CGDisplayVendorNumber(id)
        let kind = classify(builtIn: builtIn, ownVirtual: input.isOwnVirtual, vendor: vendor, coreDisplay: cd, monitorPanel: mp)
        let mirrorMaster = CGDisplayMirrorsDisplay(id)
        let screenSize = CGDisplayScreenSize(id)

        var manufactureYear: Int?
        if let year = Value.int(cd["DisplayYearManufacture"]), (1990...2200).contains(year) { manufactureYear = year }
        var manufactureWeek: Int?
        if let week = Value.int(cd["DisplayWeekManufacture"]), (1...54).contains(week) { manufactureWeek = week }

        let edr = input.screen.map { Double($0.maximumPotentialExtendedDynamicRangeColorComponentValue) } ?? 1
        return DisplayInfo(
            id: id,
            key: DisplayKey.make(for: id),
            name: name(id: id, kind: kind, coreDisplay: cd, monitorPanel: mp, screen: input.screen),
            kind: kind,
            vendorID: vendor,
            productID: CGDisplayModelNumber(id),
            serialNumber: CGDisplaySerialNumber(id),
            isMain: CGDisplayIsMain(id) == 1,
            isActive: CGDisplayIsActive(id) == 1,
            isAsleep: CGDisplayIsAsleep(id) == 1,
            isInMirrorSet: CGDisplayIsInMirrorSet(id) == 1,
            mirrorMaster: mirrorMaster != kCGNullDirectDisplay && mirrorMaster != id && input.online.contains(mirrorMaster)
                ? mirrorMaster : nil,
            bounds: CGDisplayBounds(id),
            currentMode: input.currentMode,
            rotation: normalizedRotation(CGDisplayRotation(id)),
            canRotate: Value.bool(mp["canChangeOrientation"]) || Value.bool(cd["kCGDisplaySupportsRotation"]),
            physicalSizeMM: screenSize.width > 0 && screenSize.height > 0 ? screenSize : .zero,
            supportsHDR: Value.bool(mp["hasHDRModes"]) || EKSLSDisplaySupportsHDR(id),
            isHDREnabled: Value.bool(mp["preferHDRModes"]) || EKSLSDisplayIsHDREnabled(id),
            edrHeadroom: edr.isFinite ? max(1, edr) : 1,
            // The panel's notch, also while a below-notch mode hides it (the safe area is then empty).
            hasNotch: input.isNotchedPanel || (input.screen?.safeAreaInsets.top ?? 0) > 0,
            isOwnVirtual: input.isOwnVirtual,
            transport: transport(kind: kind, coreDisplay: cd, framebuffer: input.framebuffer),
            manufactureYear: manufactureYear,
            manufactureWeek: manufactureWeek,
            supportsUnderscan: mp["supportsUnderscan"] != nil ? Value.bool(mp["supportsUnderscan"]) : Value.bool(cd["DisplaySupportsUnderscan"]),
            hasXDRPresets: Value.bool(mp["hasPresets"])
        )
    }

    // MARK: Kind

    static func classify(builtIn: Bool, ownVirtual: Bool, vendor: UInt32, coreDisplay cd: [String: Any],
                         monitorPanel mp: [String: Any]) -> DisplayKind {
        if builtIn { return .builtIn }
        if ownVirtual || vendor == EkranApp.virtualVendorID { return .virtual }
        if Value.bool(mp["isSidecarDisplay"]) { return .sidecar }
        if Value.bool(cd["kCGDisplayIsAirPlay"]) || Value.bool(mp["isAirPlayDisplay"]) { return .airPlay }
        if Value.bool(cd["kCGDisplayIsVirtualDevice"]) { return .virtual }
        return .external
    }

    // MARK: Name

    /// CoreDisplay product name (en_US preferred) → NSScreen.localizedName → MonitorPanel name → "Display <id>".
    /// Built-in panels prefer NSScreen's name ("Built-in Retina Display") over CoreDisplay's generic "Color LCD".
    static func name(id: DisplayID, kind: DisplayKind, coreDisplay cd: [String: Any], monitorPanel mp: [String: Any],
                     screen: NSScreen?) -> String {
        let productName = localizedProductName(cd["DisplayProductName"])
        let screenName = Value.string(screen?.localizedName)
        let panelName = Value.string(mp["displayName"])
        let candidates = kind == .builtIn ? [screenName, panelName, productName] : [productName, screenName, panelName]
        return candidates.compactMap { $0 }.first ?? "Display \(id)"
    }

    static func localizedProductName(_ value: Any?) -> String? {
        if let name = Value.string(value) { return name }
        guard let names = value as? [String: Any], !names.isEmpty else { return nil }
        for locale in ["en_US", "en", "en_GB"] {
            if let name = Value.string(names[locale]) { return name }
        }
        if let english = names.keys.sorted().first(where: { $0.hasPrefix("en") }), let name = Value.string(names[english]) {
            return name
        }
        return names.keys.sorted().lazy.compactMap { Value.string(names[$0]) }.first
    }

    // MARK: Transport

    /// Connection label. CoreDisplay "kDisplayTransportType" mirrors QuartzCore's CADisplay transport
    /// (verified mapping: 1 = DisplayPort, 2 = DVI, 3 = HDMI, 4 = MIPI, 5 = VGA, 0 = other).
    static func transport(kind: DisplayKind, coreDisplay cd: [String: Any], framebuffer: FramebufferInfo?) -> String? {
        switch kind {
        case .builtIn: return "Built-in"
        case .sidecar: return "Sidecar"
        case .airPlay: return "AirPlay"
        case .virtual: return "Virtual"
        case .external, .unknown: break
        }
        if let downstream = framebuffer?.transportDownstream, let label = transportLabel(downstream) { return label }
        if Value.bool(cd["IODisplayIsHDMISink"]) { return "HDMI" }
        switch Value.int(cd["kDisplayTransportType"]) {
        case 1: return "DisplayPort"
        case 2: return "DVI"
        case 3: return "HDMI"
        case 4: return "MIPI"
        case 5: return "VGA"
        default: break
        }
        if let upstream = framebuffer?.transportUpstream, let label = transportLabel(upstream) { return label }
        return nil
    }

    static func transportLabel(_ registryValue: String) -> String? {
        let value = registryValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        switch value.uppercased() {
        case "HDMI": return "HDMI"
        case "DP", "DISPLAYPORT", "EDP": return "DisplayPort"
        case "DVI": return "DVI"
        case "VGA": return "VGA"
        case "USB-C", "USBC", "TYPE-C", "TYPEC": return "USB-C"
        case "TBT", "THUNDERBOLT": return "Thunderbolt"
        case "MIPI": return "MIPI"
        default: return value
        }
    }

    // MARK: Helpers

    /// Snaps CGDisplayRotation to 0/90/180/270.
    static func normalizedRotation(_ degrees: Double) -> Int {
        guard degrees.isFinite else { return 0 }
        let value = ((Int(degrees.rounded()) % 360) + 360) % 360
        return [0, 90, 180, 270].min { lhs, rhs in
            let a = abs(lhs - value), b = abs(rhs - value)
            return min(a, 360 - a) < min(b, 360 - b)
        } ?? 0
    }
}

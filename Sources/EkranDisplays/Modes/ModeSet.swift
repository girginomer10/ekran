import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

/// IOKit display mode flags (IOGraphicsTypes.h).
enum IOModeFlag {
    static let safe: UInt32 = 0x0000_0002
    static let `default`: UInt32 = 0x0000_0004
    static let interlaced: UInt32 = 0x0000_0040
    static let neverShow: UInt32 = 0x0000_0080
    static let television: UInt32 = 0x0010_0000
    static let native: UInt32 = 0x0200_0000
}

/// One entry of MonitorPanel's mode list (EKMPCopyAllModes).
///
/// Note on `isSafe`: MPDisplayMode.isSafeMode mirrors IOKit's kDisplayModeSafeFlag (verified identical to
/// `ioFlags & 0x2` for every public mode). It means the mode is SAFE for the display, so a mode is
/// considered unsafe when that flag is ABSENT (plus TV and interlaced modes).
struct MPModeRecord {
    let modeNumber: Int32
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let minRefreshRate: Double
    let isHiDPI: Bool
    let isNative: Bool
    let isDefault: Bool
    let isUserVisible: Bool
    let isSafe: Bool
    let isTVMode: Bool
    let isInterlaced: Bool
    let isStretched: Bool
    let isProMotion: Bool
    let isVRR: Bool

    init?(_ dict: [String: Any]) {
        guard let number = Value.int(dict["modeNumber"]), number >= 0, number <= Int(Int32.max) else { return nil }
        let width = Value.int(dict["width"]) ?? 0
        let height = Value.int(dict["height"]) ?? 0
        guard width > 0, height > 0 else { return nil }
        modeNumber = Int32(number)
        self.width = width
        self.height = height
        isHiDPI = Value.bool(dict["isHiDPI"])
        let pixelsWide = Value.int(dict["pixelWidth"]) ?? 0
        let pixelsHigh = Value.int(dict["pixelHeight"]) ?? 0
        pixelWidth = pixelsWide > 0 ? pixelsWide : (isHiDPI ? width * 2 : width)
        pixelHeight = pixelsHigh > 0 ? pixelsHigh : (isHiDPI ? height * 2 : height)
        refreshRate = max(0, Value.double(dict["refreshRate"]) ?? 0)
        minRefreshRate = max(0, Value.double(dict["minRefreshRate"]) ?? 0)
        isNative = Value.bool(dict["isNative"])
        isDefault = Value.bool(dict["isDefault"])
        isUserVisible = Value.bool(dict["isUserVisible"], default: true)
        isSafe = Value.bool(dict["isSafeMode"], default: true)
        isTVMode = Value.bool(dict["isTVMode"])
        isInterlaced = Value.bool(dict["isInterlaced"])
        isStretched = Value.bool(dict["isStretched"])
        isProMotion = Value.bool(dict["isProMotion"])
        isVRR = Value.bool(dict["isVRR"])
    }

    var isUnsafe: Bool { isTVMode || isInterlaced || !isSafe }

    func displayMode(hidden: Bool) -> DisplayMode {
        DisplayMode(modeID: modeNumber, width: width, height: height, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                    refreshRate: refreshRate, isNative: isNative, isDefault: isDefault,
                    isUsableForDesktopGUI: !(isTVMode || isInterlaced), isHidden: hidden, isVRR: isVRR, isProMotion: isProMotion)
    }

    /// Returns nil when `list` is nil or contains no valid mode records so callers fall back to CGS hidden modes
    /// instead of caching an empty MonitorPanel list.
    static func parse(_ list: [[String: Any]]?) -> [MPModeRecord]? {
        guard let parsed = list?.compactMap(MPModeRecord.init), !parsed.isEmpty else { return nil }
        return parsed
    }
}

/// MonitorPanel modes captured for a given public mode list (identified by its fingerprint).
struct MonitorPanelModes {
    let fingerprint: Int
    let records: [MPModeRecord]
}

/// All modes of one display: public (CGDisplayCopyAllDisplayModes with low-resolution duplicates) plus the
/// hidden ones only MonitorPanel/CGS know about. Immutable; rebuilt when the public mode list changes.
struct ModeSet {
    /// Hash of the public mode list this set was built from (detects stale caches, e.g. reused display IDs).
    let fingerprint: Int
    /// Built with everything available for this display (MonitorPanel consulted on the main thread, or
    /// MonitorPanel unavailable). Non-final sets (built off the main thread from CGS) are not cached.
    let isFinal: Bool
    let sortedPublic: [DisplayMode]
    /// Public + every hidden mode (unsafe ones included), sorted.
    let sortedAll: [DisplayMode]
    let unsafeHiddenIDs: Set<Int32>
    let byID: [Int32: DisplayMode]
    /// Mode IDs whose metadata (including `isVRR`) came from MonitorPanel.
    let monitorPanelModeIDs: Set<Int32>
    /// Lower bound of variable refresh modes (MonitorPanel minRefreshRate).
    let minRefreshByID: [Int32: Double]
    /// A built-in panel with a camera notch (natively taller than 16:10); its modes carry `isBelowNotch`.
    let isNotchedPanel: Bool

    /// True when MonitorPanel supplied mode metadata for this set.
    var hasMonitorPanel: Bool { !monitorPanelModeIDs.isEmpty }

    func list(includeHidden: Bool, hideUnsafe: Bool) -> [DisplayMode] {
        guard includeHidden else { return sortedPublic }
        guard hideUnsafe, !unsafeHiddenIDs.isEmpty else { return sortedAll }
        return sortedAll.filter { !unsafeHiddenIDs.contains($0.modeID) }
    }

    var nativeMode: DisplayMode? {
        let natives = sortedAll.filter(\.isNative)
        return natives.first { !$0.isHidden } ?? natives.first
    }

    /// The display's default mode (a mode the display is known to show), else its native mode.
    var safeFallbackMode: DisplayMode? {
        sortedPublic.first { $0.isDefault && $0.isUsableForDesktopGUI } ?? nativeMode ?? sortedPublic.first
    }

    /// The listed mode for a CoreGraphics mode (falls back to converting it, e.g. for a mode the list lacks).
    /// When the public list (built with `kCGDisplayShowDuplicateLowResolutionModes`) is non-empty, an unlisted mode
    /// is genuinely not public and is marked hidden.
    func mode(for cgMode: CGDisplayMode) -> DisplayMode {
        if let known = byID[cgMode.ioDisplayModeID] { return known }
        let converted = ModeSet.convert(cgMode, monitorPanel: nil, isHidden: !sortedPublic.isEmpty)
        return isNotchedPanel ? ModeSet.markingNotch(converted) : converted
    }

    // MARK: Building

    static let publicOptions = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary

    static func publicModes(_ id: DisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(id, publicOptions) as? [CGDisplayMode]) ?? []
    }

    static func fingerprint(_ modes: [CGDisplayMode]) -> Int {
        var hasher = Hasher()
        hasher.combine(modes.count)
        for mode in modes {
            hasher.combine(mode.ioDisplayModeID)
            hasher.combine(mode.width)
            hasher.combine(mode.height)
            hasher.combine(mode.pixelWidth)
            hasher.combine(mode.pixelHeight)
            hasher.combine(Int((mode.refreshRate * 100).rounded()))
            hasher.combine(mode.ioFlags)
        }
        return hasher.finalize()
    }

    static func convert(_ mode: CGDisplayMode, monitorPanel record: MPModeRecord?, isHidden: Bool = false) -> DisplayMode {
        let flags = mode.ioFlags
        let refresh = mode.refreshRate > 0 ? mode.refreshRate : (record?.refreshRate ?? 0)
        return DisplayMode(modeID: mode.ioDisplayModeID, width: mode.width, height: mode.height,
                           pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, refreshRate: refresh,
                           isNative: flags & IOModeFlag.native != 0, isDefault: flags & IOModeFlag.default != 0,
                           isUsableForDesktopGUI: mode.isUsableForDesktopGUI(), isHidden: isHidden,
                           isVRR: record?.isVRR ?? false, isProMotion: record?.isProMotion ?? false)
    }

    /// Builds the set. `monitorPanel` nil = no MonitorPanel data (hidden modes then come from the CGS table).
    static func build(displayID: DisplayID, publicModes: [CGDisplayMode], fingerprint: Int,
                      monitorPanel records: [MPModeRecord]?, isFinal: Bool) -> ModeSet {
        var recordsByNumber: [Int32: MPModeRecord] = [:]
        for record in records ?? [] where recordsByNumber[record.modeNumber] == nil {
            recordsByNumber[record.modeNumber] = record
        }

        var seen = Set<Int32>()
        var publicList: [DisplayMode] = []
        for mode in publicModes where seen.insert(mode.ioDisplayModeID).inserted {
            publicList.append(convert(mode, monitorPanel: recordsByNumber[mode.ioDisplayModeID]))
        }

        var hiddenList: [DisplayMode] = []
        var unsafe = Set<Int32>()
        if let records, !records.isEmpty {
            for record in records where seen.insert(record.modeNumber).inserted {
                hiddenList.append(record.displayMode(hidden: true))
                if record.isUnsafe { unsafe.insert(record.modeNumber) }
            }
        } else {
            for mode in cgsHiddenModes(displayID, excluding: seen) {
                seen.insert(mode.mode.modeID)
                hiddenList.append(mode.mode)
                if mode.unsafe { unsafe.insert(mode.mode.modeID) }
            }
        }

        let notched = hasNotch(displayID, modes: publicList + hiddenList)
        if notched {
            publicList = publicList.map(markingNotch)
            hiddenList = hiddenList.map(markingNotch)
        }

        var byID: [Int32: DisplayMode] = [:]
        for mode in publicList + hiddenList { byID[mode.modeID] = mode }
        var minRefresh: [Int32: Double] = [:]
        for record in records ?? [] where record.isVRR && record.minRefreshRate > 0 {
            minRefresh[record.modeNumber] = record.minRefreshRate
        }
        return ModeSet(fingerprint: fingerprint, isFinal: isFinal,
                       sortedPublic: publicList.sorted(by: order), sortedAll: (publicList + hiddenList).sorted(by: order),
                       unsafeHiddenIDs: unsafe, byID: byID, monitorPanelModeIDs: Set(recordsByNumber.keys),
                       minRefreshByID: minRefresh, isNotchedPanel: notched)
    }

    // MARK: Notch

    /// Pixel aspect ratio (width / height) from which a mode leaves out the notch band: 16:10. Notched MacBook panels
    /// are natively taller (3024x1964, 3456x2234, 2560x1664, 2880x1864 ≈ 1.54), and macOS draws modes of 16:10 or
    /// wider (e.g. 1512x945 instead of 1512x982) below the camera housing. The small tolerance absorbs rounding.
    private static let belowNotchAspect = 1.6 - 0.008

    /// A built-in panel whose native mode is taller than 16:10 has a notch. Derived from the native mode rather than
    /// the current safe area, so it stays true while a below-notch mode is active.
    static func hasNotch(_ id: DisplayID, modes: [DisplayMode]) -> Bool {
        guard CGDisplayIsBuiltin(id) == 1 else { return false }
        func area(_ mode: DisplayMode) -> Int { mode.pixelWidth * mode.pixelHeight }
        let native = modes.filter(\.isNative).max { area($0) < area($1) } ?? modes.max { area($0) < area($1) }
        guard let native, let aspect = pixelAspect(native) else { return false }
        return aspect < belowNotchAspect
    }

    static func markingNotch(_ mode: DisplayMode) -> DisplayMode {
        var marked = mode
        marked.isBelowNotch = (pixelAspect(mode) ?? 0) >= belowNotchAspect
        return marked
    }

    private static func pixelAspect(_ mode: DisplayMode) -> Double? {
        guard mode.pixelWidth > 0, mode.pixelHeight > 0 else { return nil }
        return Double(mode.pixelWidth) / Double(mode.pixelHeight)
    }

    /// Hidden modes from the CGS mode table (fallback when MonitorPanel is unavailable). CGS flags carry no
    /// "safe" bit, so only TV / interlaced / never-show modes count as unsafe here.
    private static func cgsHiddenModes(_ id: DisplayID, excluding known: Set<Int32>) -> [(mode: DisplayMode, unsafe: Bool)] {
        guard let table = EKCGSCopyAllDisplayModes(id) else { return [] }
        var result: [(mode: DisplayMode, unsafe: Bool)] = []
        for entry in table {
            guard let number = entry["modeNumber"]?.int32Value, number >= 0, !known.contains(number) else { continue }
            let width = entry["width"]?.intValue ?? 0
            let height = entry["height"]?.intValue ?? 0
            guard width > 0, height > 0 else { continue }
            let flags = UInt32(truncatingIfNeeded: entry["flags"]?.intValue ?? 0)
            let density = entry["density"]?.doubleValue ?? 1
            let pixelWidth = entry["pixelWidth"]?.intValue ?? Int((Double(width) * max(1, density)).rounded())
            let pixelHeight = entry["pixelHeight"]?.intValue ?? Int((Double(height) * max(1, density)).rounded())
            let interlaced = flags & IOModeFlag.interlaced != 0
            let television = flags & IOModeFlag.television != 0
            let mode = DisplayMode(modeID: number, width: width, height: height, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                   refreshRate: max(0, entry["refreshRate"]?.doubleValue ?? 0),
                                   isNative: flags & IOModeFlag.native != 0, isDefault: flags & IOModeFlag.default != 0,
                                   isUsableForDesktopGUI: !(interlaced || television), isHidden: true)
            result.append((mode, interlaced || television || flags & IOModeFlag.neverShow != 0))
        }
        return result
    }

    /// Width desc, height desc, HiDPI first, refresh desc; then fixed refresh before VRR, public before hidden.
    static func order(_ a: DisplayMode, _ b: DisplayMode) -> Bool {
        if a.width != b.width { return a.width > b.width }
        if a.height != b.height { return a.height > b.height }
        if a.isHiDPI != b.isHiDPI { return a.isHiDPI }
        if a.pixelWidth != b.pixelWidth { return a.pixelWidth > b.pixelWidth }
        if abs(a.refreshRate - b.refreshRate) > 0.001 { return a.refreshRate > b.refreshRate }
        if a.isVRR != b.isVRR { return !a.isVRR }
        if a.isHidden != b.isHidden { return !a.isHidden }
        return a.modeID < b.modeID
    }
}

/// Lock-protected mode caches (per display ID).
struct ModeStore {
    var sets: [DisplayID: ModeSet] = [:]
    var monitorPanelModes: [DisplayID: MonitorPanelModes] = [:]
    /// Displays MonitorPanel did not know during the last refresh (looking them up again outside a refresh would
    /// rebuild MonitorPanel's manager on every call, so they are skipped until the next refresh).
    var unknownToMonitorPanel: Set<DisplayID> = []
}

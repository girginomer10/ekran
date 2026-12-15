import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

/// Direct CoreGraphics queries used by the virtual screen service. Queries are thread-safe; the two
/// configuration fallbacks (`selectMode`, `configureMirror`) must run on the main thread and are only used
/// when the display service cannot do the job (e.g. it does not know a freshly created display yet).
///
/// CoreGraphics' boolean display queries (CGDisplayIsMain, IsBuiltin, IsActive, IsAsleep, …) return 1 or 0 for
/// displays the window server knows and -1 for any other ID (a helper that never came online, a destroyed
/// display), and CGDisplayMirrorsDisplay returns 0xFFFFFFFF for such IDs. So only a definite 1 (or 0) is trusted
/// here, and a mirror master must be an online display.
enum DisplayProbe {
    /// IOKit kDisplayModeNativeFlag.
    static let nativeModeFlag: UInt32 = 0x0200_0000

    /// Online displays (includes mirrored and sleeping displays).
    static func onlineDisplays() -> [DisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func isOnline(_ id: DisplayID) -> Bool {
        id != kCGNullDirectDisplay && onlineDisplays().contains(id)
    }

    /// The online display `id` mirrors; nil if it is not a mirror (or `id` / the reported master is unknown to the
    /// window server — CGDisplayMirrorsDisplay reports 0xFFFFFFFF for unknown IDs).
    static func mirrorMaster(of id: DisplayID) -> DisplayID? {
        guard id != kCGNullDirectDisplay else { return nil }
        let master = CGDisplayMirrorsDisplay(id)
        guard master != kCGNullDirectDisplay, master != id else { return nil }
        return onlineDisplays().contains(master) ? master : nil
    }

    /// True if another online display mirrors `id`.
    static func isMirrorMaster(_ id: DisplayID) -> Bool {
        guard id != kCGNullDirectDisplay else { return false }
        return onlineDisplays().contains { $0 != id && CGDisplayMirrorsDisplay($0) == id }
    }

    /// True only for the current main display (false for IDs the window server does not know).
    static func isMain(_ id: DisplayID) -> Bool { CGDisplayIsMain(id) == 1 }

    /// True only for a known built-in panel (false for IDs the window server does not know).
    static func isBuiltIn(_ id: DisplayID) -> Bool { CGDisplayIsBuiltin(id) == 1 }

    /// An online display that is neither drawable nor asleep: turned off in software (soft-disconnected by Ekran
    /// or another app, or still coming back after being re-enabled). Only meaningful for a display that is not part
    /// of a mirror set (mirrored panels may report themselves inactive). False for unknown IDs.
    static func isSwitchedOff(_ id: DisplayID) -> Bool {
        CGDisplayIsActive(id) == 0 && CGDisplayIsAsleep(id) == 0
    }

    /// CoreDisplay's virtual-device flag (covers virtual displays created by other apps).
    static func isVirtualDevice(_ id: DisplayID) -> Bool {
        if CGDisplayVendorNumber(id) == EkranApp.virtualVendorID { return true }
        guard let info = EKCoreDisplayCopyInfoDictionary(id) as NSDictionary? else { return false }
        return (info["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue ?? false
    }

    /// All public modes including HiDPI duplicates.
    static func allModes(_ id: DisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
    }

    /// Native panel size in pixels: the mode flagged native, else the largest mode.
    static func nativePixelSize(_ id: DisplayID) -> ResolutionSize? {
        let modes = allModes(id)
        let native = modes.filter { ($0.ioFlags & nativeModeFlag) != 0 }
        let pool = native.isEmpty ? modes : native
        guard let best = pool.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) else {
            return nil
        }
        return ResolutionSize(width: best.pixelWidth, height: best.pixelHeight)
    }

    /// Refresh rate of the current mode (nil if unknown / 0).
    static func currentRefreshRate(_ id: DisplayID) -> Double? {
        guard let mode = CGDisplayCopyDisplayMode(id), mode.refreshRate > 0 else { return nil }
        return mode.refreshRate
    }

    /// Current mode in points and whether it is HiDPI.
    static func currentPointSize(_ id: DisplayID) -> (size: ResolutionSize, isHiDPI: Bool)? {
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.height > 0 else { return nil }
        return (ResolutionSize(width: mode.width, height: mode.height), mode.pixelWidth > mode.width)
    }

    /// Diagonal in inches from the reported physical size (nil if unknown).
    static func physicalDiagonalInches(_ id: DisplayID) -> Double? {
        let size = CGDisplayScreenSize(id)
        guard size.width > 1, size.height > 1 else { return nil }
        return (size.width * size.width + size.height * size.height).squareRoot() / 25.4
    }

    /// Fallback mode switch through the public API. MAIN THREAD. Returns true on success. Only for Ekran's own
    /// displays (HiDPI helpers and virtual screens): it commits permanently, which for a physical display would skip
    /// DisplayService's "Keep this resolution?" confirmation, so any other display is refused.
    @discardableResult
    static func selectMode(_ spec: DisplayModeSpec, on id: DisplayID) -> Bool {
        guard CGDisplayVendorNumber(id) == EkranApp.virtualVendorID else { return false }
        let candidates = allModes(id).filter {
            $0.width == spec.width && $0.height == spec.height && ($0.pixelWidth > $0.width) == spec.hiDPI
        }
        let target = spec.refreshRate ?? 0
        guard let best = candidates.min(by: { abs($0.refreshRate - target) < abs($1.refreshRate - target) }) else {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, id, best, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    /// Fallback mirroring through the public API (session scope). MAIN THREAD. Returns true on success.
    @discardableResult
    static func configureMirror(_ id: DisplayID, of master: DisplayID?) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(config, id, master ?? kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}

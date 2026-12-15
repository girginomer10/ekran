import AppKit
import CoreGraphics
import ScreenCaptureKit
import EkranCore

enum StreamLog {
    static let category = "stream"
}

// MARK: - Options

extension PIPOptions {
    /// Copy with every value clamped to what the stream service supports.
    func sanitized() -> PIPOptions {
        var o = self
        o.frameRate = min(max(o.frameRate, 1), 240)
        // A fully transparent window could never be found again, so keep a visible minimum.
        o.opacity = o.opacity.isFinite ? min(max(o.opacity, 0.1), 1) : 1
        o.rotation = PIPOptions.normalizedRotation(o.rotation)
        o.crop = o.crop.sanitized()
        o.initialScale = o.initialScale.isFinite ? min(max(o.initialScale, 0.05), 1) : 0.3
        return o
    }

    /// Snaps any angle to 0, 90, 180 or 270.
    static func normalizedRotation(_ degrees: Int) -> Int {
        let wrapped = ((degrees % 360) + 360) % 360
        return (Int((Double(wrapped) / 90).rounded()) * 90) % 360
    }

    /// 90° and 270° swap the displayed width and height.
    var isRotatedSideways: Bool { rotation == 90 || rotation == 270 }
}

extension NormalizedRect {
    /// Smallest crop side (fraction of the display).
    static let minimumSide = 0.05

    /// Clamped into the unit square with a minimum size; near-full rectangles collapse to `.full`.
    func sanitized() -> NormalizedRect {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else { return .full }
        let nx = min(max(x, 0), 1 - Self.minimumSide)
        let ny = min(max(y, 0), 1 - Self.minimumSide)
        let nw = min(max(width, Self.minimumSide), 1 - nx)
        let nh = min(max(height, Self.minimumSide), 1 - ny)
        let rect = NormalizedRect(x: nx, y: ny, width: nw, height: nh)
        return rect.isFull ? .full : rect
    }

    func isApproximately(_ other: NormalizedRect) -> Bool {
        abs(x - other.x) < 0.001 && abs(y - other.y) < 0.001
            && abs(width - other.width) < 0.001 && abs(height - other.height) < 0.001
    }
}

/// Crop presets offered in the PIP context menu. Rectangles are normalized with the origin at the
/// top-left corner of the source display or window (the same orientation ScreenCaptureKit's sourceRect uses).
enum CropPreset: CaseIterable {
    case full, leftHalf, rightHalf, topHalf, bottomHalf, center

    func title(forWindow: Bool) -> String {
        switch self {
        case .full: return forWindow ? "Full Window" : "Full Display"
        case .leftHalf: return "Left Half"
        case .rightHalf: return "Right Half"
        case .topHalf: return "Top Half"
        case .bottomHalf: return "Bottom Half"
        case .center: return "Center 50%"
        }
    }

    var rect: NormalizedRect {
        switch self {
        case .full: return .full
        case .leftHalf: return NormalizedRect(x: 0, y: 0, width: 0.5, height: 1)
        case .rightHalf: return NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .topHalf: return NormalizedRect(x: 0, y: 0, width: 1, height: 0.5)
        case .bottomHalf: return NormalizedRect(x: 0, y: 0.5, width: 1, height: 0.5)
        case .center: return NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        }
    }
}

// MARK: - Source geometry

/// Geometry of a display as CoreGraphics reports it (system rotation already applied).
struct SourceGeometry: Equatable {
    /// Global bounds size in points.
    var pointSize: CGSize
    /// Backing store size in pixels.
    var pixelSize: CGSize
    /// System rotation in degrees.
    var rotation: Int

    /// Backing pixels per point.
    var scale: CGFloat { pointSize.width > 0 ? pixelSize.width / pointSize.width : 1 }

    static func current(for id: DisplayID) -> SourceGeometry? {
        let bounds = CGDisplayBounds(id)
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }
        var scale: CGFloat = 1
        if let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.pixelWidth > 0 {
            scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
        }
        return SourceGeometry(
            pointSize: bounds.size,
            pixelSize: CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded()),
            rotation: Int(CGDisplayRotation(id).rounded())
        )
    }

    /// Geometry of a window of `size` points on a display with `scale` backing pixels per point (never rotated).
    static func window(size: CGSize, scale: CGFloat) -> SourceGeometry {
        // A degenerate size would produce a 16×16 capture; fall back to a common window size until the next update.
        let points = size.isUsable ? size : CGSize(width: 1280, height: 800)
        let factor = scale.isFinite && scale > 0 ? scale : 1
        return SourceGeometry(pointSize: points,
                              pixelSize: CGSize(width: (points.width * factor).rounded(), height: (points.height * factor).rounded()),
                              rotation: 0)
    }

    /// True when a running capture has to be rebuilt (resolution, scale or rotation changed).
    func differs(from other: SourceGeometry) -> Bool {
        abs(pointSize.width - other.pointSize.width) > 0.5 || abs(pointSize.height - other.pointSize.height) > 0.5
            || abs(pixelSize.width - other.pixelSize.width) > 1 || abs(pixelSize.height - other.pixelSize.height) > 1
            || rotation != other.rotation
    }

    /// Crop rectangle in display points (origin at the display's top-left corner).
    func cropRect(_ crop: NormalizedRect) -> CGRect {
        CGRect(x: CGFloat(crop.x) * pointSize.width,
               y: CGFloat(crop.y) * pointSize.height,
               width: CGFloat(crop.width) * pointSize.width,
               height: CGFloat(crop.height) * pointSize.height)
    }

    /// Size in points of what a window shows for `options`: crop applied, then the option's rotation.
    func displayedSize(for options: PIPOptions) -> CGSize {
        let rect = cropRect(options.crop)
        return options.isRotatedSideways ? CGSize(width: rect.height, height: rect.width) : rect.size
    }
}

// MARK: - Display queries

enum DisplayQuery {
    /// Displays that can currently be drawn to (excludes soft-disconnected / offline displays and the members of a
    /// hardware mirror set other than its master, e.g. a HiDPI-mirrored panel).
    static func activeDisplays() -> [DisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func isActive(_ id: DisplayID) -> Bool {
        activeDisplays().contains(id)
    }

    /// The display ScreenCaptureKit can capture for `id` — the same rule as AppState.captureSource(for:): the HiDPI
    /// helper of a HiDPI-mirrored panel, else the master of a mirrored display, else `id` itself. A mirrored panel has
    /// no picture (and no NSScreen) of its own; its master is the screen it actually shows. Idempotent.
    /// Any thread: the HiDPI mapping is read from AppState on the main thread only; elsewhere the live CoreGraphics
    /// mirror master answers (a HiDPI-mirrored panel mirrors its helper, so it is the same display).
    static func captureSource(for id: DisplayID) -> DisplayID {
        if Thread.isMainThread, let helper = AppState.shared.hiDPIMirrors[id] { return helper }
        return liveCaptureSource(for: id)
    }

    /// The capture display according to CoreGraphics alone: the mirror master of a mirrored display (for a
    /// HiDPI-mirrored panel, its helper), else `id`. Any thread.
    static func liveCaptureSource(for id: DisplayID) -> DisplayID {
        let master = CGDisplayMirrorsDisplay(id)
        return master != kCGNullDirectDisplay ? master : id
    }

    /// The active display showing `id`'s picture: captureSource(for:) — or, while AppState's HiDPI map lags behind a
    /// reconfiguration for a moment, the live CoreGraphics answer; nil when neither is active. Any thread.
    static func activeCaptureSource(for id: DisplayID) -> DisplayID? {
        let mapped = captureSource(for: id)
        if isActive(mapped) { return mapped }
        let live = liveCaptureSource(for: id)
        return live != mapped && isActive(live) ? live : nil
    }

    /// activeCaptureSource(for:), else captureSource(for:): for comparisons and placement even while nothing is active.
    static func resolvedCaptureSource(for id: DisplayID) -> DisplayID {
        activeCaptureSource(for: id) ?? captureSource(for: id)
    }

    /// Maps a HiDPI helper to the physical display it serves (identity for every other display). The mapping lives
    /// in AppState, so off the main thread this is the identity.
    static func physicalDisplay(for id: DisplayID) -> DisplayID {
        Thread.isMainThread ? AppState.shared.physicalDisplay(for: id) : id
    }

    /// User-facing name: alias / system name from AppState, else the NSScreen name. Main thread only.
    static func name(for id: DisplayID) -> String {
        if AppState.shared.display(id) != nil { return AppState.shared.displayName(id) }
        if let screen = NSScreen.screen(for: id) { return screen.localizedName }
        return "Display \(id)"
    }

    /// Virtual screens nobody can see, which PIP windows should avoid. A virtual screen that a physical display
    /// mirrors — a HiDPI helper above all — is exactly what that panel shows, so it counts as visible. Main thread only.
    static func isInvisibleVirtual(_ id: DisplayID) -> Bool {
        let state = AppState.shared
        if state.hiDPIHelperIDs.contains(id) { return false }
        if state.displays.contains(where: { $0.mirrorMaster == id && !$0.isVirtual && !$0.isOwnVirtual }) { return false }
        if let info = state.display(id) { return info.kind == .virtual || info.isOwnVirtual }
        return Services.virtualScreens?.isOwnVirtualDisplay(id) ?? false
    }
}

// MARK: - Errors

enum StreamError: LocalizedError {
    case permissionMissing
    case sourceUnavailable(String)
    case targetUnavailable(String)
    case sameSourceAndTarget
    case noShareableContent
    case displayNotCapturable(String)
    /// The window to show no longer exists.
    case windowUnavailable
    /// The window exists but ScreenCaptureKit does not offer it for capture.
    case windowNotCapturable(String)
    case ownWindow
    /// The system picker returned something other than a single window.
    case notAWindow

    var errorDescription: String? {
        switch self {
        case .permissionMissing:
            return "Screen Recording permission is required. Allow Ekran in System Settings › Privacy & Security › Screen & System Audio Recording, then try again."
        case .sourceUnavailable(let name):
            return "“\(name)” is not connected or not active."
        case .targetUnavailable(let name):
            return "The target display “\(name)” is not connected or not active."
        case .sameSourceAndTarget:
            return "A display cannot be streamed onto itself or onto a display that mirrors it. Choose a different target display."
        case .noShareableContent:
            return "macOS did not return any displays that can be captured."
        case .displayNotCapturable(let name):
            return "“\(name)” is not available for screen capture right now (it may be reconfiguring)."
        case .windowUnavailable:
            return "The window is no longer open."
        case .windowNotCapturable(let name):
            return "The window “\(name)” is not available for screen capture right now."
        case .ownWindow:
            return "Ekran’s own windows cannot be shown in Picture in Picture."
        case .notAWindow:
            return "Choose a single window to show in Picture in Picture."
        }
    }

    /// ScreenCaptureKit error codes (SCStreamErrorCode). Raw values keep this usable on macOS 14,
    /// where some newer cases are not available.
    enum Code {
        static let userDeclined = -3801
        static let failedToStart = -3802
        static let missingEntitlements = -3803
        static let connectionInvalid = -3804
        static let connectionInterrupted = -3805
        static let noMatchingContext = -3806
        static let internalError = -3811
        static let invalidParameter = -3812
        static let noWindowList = -3813
        static let noDisplayList = -3814
        static let noCaptureSource = -3815
        static let userStopped = -3817
        static let systemStopped = -3821
    }

    /// ScreenCaptureKit error code, nil for other errors.
    static func code(of error: Error) -> Int? {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain ? ns.code : nil
    }

    /// Errors after which an automatic restart is worth trying.
    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let streamError = error as? StreamError {
            switch streamError {
            case .noShareableContent, .displayNotCapturable, .windowNotCapturable: return true
            default: return false
            }
        }
        guard let code = code(of: error) else { return true }
        switch code {
        case Code.userDeclined, Code.missingEntitlements, Code.userStopped, Code.invalidParameter: return false
        default: return true
        }
    }

    /// User-facing text for any capture error.
    static func message(for error: Error) -> String {
        if let streamError = error as? StreamError, let text = streamError.errorDescription { return text }
        if let code = code(of: error) {
            switch code {
            case Code.userDeclined:
                return "Screen Recording permission was denied. Allow Ekran in System Settings › Privacy & Security › Screen & System Audio Recording."
            case Code.failedToStart:
                return "The screen capture stream could not be started."
            case Code.missingEntitlements:
                return "Ekran is missing the entitlements required for screen capture."
            case Code.connectionInvalid, Code.connectionInterrupted, Code.noMatchingContext:
                return "The connection to the macOS screen capture service was interrupted."
            case Code.internalError:
                return "macOS reported an internal screen capture error."
            case Code.invalidParameter:
                return "macOS rejected the capture settings."
            case Code.noWindowList, Code.noDisplayList, Code.noCaptureSource:
                return "The display is no longer available for capture."
            case Code.userStopped:
                return "Capture was stopped from the macOS screen sharing controls."
            case Code.systemStopped:
                return "macOS stopped the screen capture stream."
            default:
                break
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? (error as NSError).localizedDescription
    }

    /// Compact description for logs.
    static func logDescription(_ error: Error) -> String {
        let ns = error as NSError
        return "\(message(for: error)) [\(ns.domain) \(ns.code)]"
    }
}

// MARK: - Geometry helpers

extension CGSize {
    /// Width / height (0 when degenerate).
    var aspectRatio: CGFloat { height > 0 ? width / height : 0 }

    var isUsable: Bool { width.isFinite && height.isFinite && width >= 1 && height >= 1 }

    func hasSameAspect(as other: CGSize) -> Bool {
        guard isUsable, other.isUsable else { return false }
        return abs(aspectRatio - other.aspectRatio) / max(other.aspectRatio, 0.0001) < 0.002
    }
}

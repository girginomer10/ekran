import AppKit
import CoreGraphics
import ScreenCaptureKit
import EkranCore

// MARK: - Window source

/// The window shown by a single-window Picture in Picture session.
struct WindowSource {
    /// CGWindowID of the captured window; kCGNullWindowID when the system picker could not tell which window was
    /// chosen (SCContentFilter.includedWindows needs macOS 15.2).
    let windowID: CGWindowID
    /// "App — Title" (or just the app name for untitled windows).
    var title: String
    /// Filter returned by the system content picker, reused for every (re)start; nil for sessions started by window ID,
    /// which look the window up in the shareable content each time.
    let pickedFilter: SCContentFilter?

    /// The window can be looked up in the window server (size, title and lifetime are followed).
    var isTrackable: Bool { windowID != kCGNullWindowID }
}

// MARK: - Window server queries

/// CoreGraphics window-server queries. Any thread.
enum WindowQuery {
    /// Windows smaller than this (points) are toolbars, badges or invisible helpers, not worth a PIP.
    static let minimumListedSide: CGFloat = 40

    /// One window as the window server reports it.
    struct Snapshot {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let ownerName: String
        /// nil when the window server did not report a title (it needs Screen Recording permission).
        let title: String?
        /// Global CoreGraphics coordinates (points, origin at the top-left of the main display).
        let bounds: CGRect
        let alpha: Double

        init?(_ info: [String: Any]) {
            guard let number = info[kCGWindowNumber as String] as? NSNumber,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            else { return nil }
            windowID = number.uint32Value
            ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            ownerName = info[kCGWindowOwnerName as String] as? String ?? ""
            title = info[kCGWindowName as String] as? String
            self.bounds = bounds
            alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        }

        var displayTitle: String { WindowQuery.displayTitle(appName: ownerName, title: title) }
    }

    /// Current state of one window; nil once it no longer exists. Also finds minimized windows and windows on
    /// other Spaces.
    static func snapshot(of windowID: CGWindowID) -> Snapshot? {
        guard windowID != kCGNullWindowID,
              let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]]
        else { return nil }
        return list.lazy.compactMap(Snapshot.init).first { $0.windowID == windowID }
    }

    /// Every on-screen window, front to back.
    static func onScreenWindows() -> [Snapshot] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return list.compactMap(Snapshot.init)
    }

    /// "App — Title", the app name alone for untitled windows (same format as CapturableWindowInfo.displayName).
    static func displayTitle(appName: String?, title: String?) -> String {
        let app = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return app.isEmpty ? "Window" : app }
        return app.isEmpty ? name : "\(app) — \(name)"
    }

    /// The active display that contains most of `bounds` (global CG points); nil when it is entirely off screen.
    static func display(containing bounds: CGRect) -> DisplayID? {
        var best: (id: DisplayID, area: CGFloat)?
        for id in DisplayQuery.activeDisplays() {
            let overlap = CGDisplayBounds(id).intersection(bounds)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best.map({ area > $0.area }) ?? true { best = (id, area) }
        }
        return best?.id
    }

    /// Geometry of a window with `bounds`, at the backing scale of the display it is mostly on.
    static func geometry(for bounds: CGRect) -> SourceGeometry {
        let display = display(containing: bounds) ?? CGMainDisplayID()
        let scale = SourceGeometry.current(for: display)?.scale ?? 1
        return .window(size: bounds.size, scale: scale)
    }

    /// The windows listCapturableWindows offers: on screen, normal window layer, visible, a useful size, a title or an
    /// owning app, not Ekran's own — front to back.
    static func capturableWindows(in content: SCShareableContent) -> [CapturableWindowInfo] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let onScreen = onScreenWindows()
        var order: [CGWindowID: Int] = [:]
        var serverInfo: [CGWindowID: Snapshot] = [:]
        for (index, snapshot) in onScreen.enumerated() {
            order[snapshot.windowID] = index
            serverInfo[snapshot.windowID] = snapshot
        }

        var listed: [(info: CapturableWindowInfo, rank: Int)] = []
        for (index, window) in content.windows.enumerated() {
            guard window.isOnScreen, window.windowLayer == 0,
                  window.frame.width >= minimumListedSide, window.frame.height >= minimumListedSide
            else { continue }
            let server = serverInfo[window.windowID]
            let ownerPID = window.owningApplication?.processID ?? server?.ownerPID ?? 0
            guard ownerPID != ownPID else { continue }
            // Fully transparent windows are invisible overlays.
            if let server, server.alpha <= 0.01 { continue }
            let title = (window.title ?? server?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let applicationName = window.owningApplication?.applicationName ?? ""
            let appName = applicationName.isEmpty ? (server?.ownerName ?? "") : applicationName
            guard !title.isEmpty || window.owningApplication != nil else { continue }
            let bundleID = window.owningApplication?.bundleIdentifier ?? ""
            let info = CapturableWindowInfo(windowID: window.windowID, title: title, appName: appName,
                                            bundleID: bundleID.isEmpty ? nil : bundleID, frame: window.frame)
            // Windows the window server did not list keep ScreenCaptureKit's order, after the ordered ones.
            listed.append((info, order[window.windowID] ?? onScreen.count + index))
        }
        return listed.sorted { $0.rank < $1.rank }.map(\.info)
    }
}

// MARK: - System window picker

/// Lets the user choose a window with the system content picker (SCContentSharingPicker) for a window PIP.
/// Main thread; the picker's observer callbacks are forwarded to the main thread.
final class WindowPickerCoordinator: NSObject, SCContentSharingPickerObserver {
    /// The user picked a window: its content filter and the options requested with pickWindowForPIP.
    var onPick: ((SCContentFilter, PIPOptions?) -> Void)?
    /// The picker could not be shown.
    var onFailure: ((Error) -> Void)?

    private var isActive = false
    private var pendingOptions: PIPOptions?

    /// Activates the shared picker for single-window selection and presents it.
    func present(options: PIPOptions?) {
        pendingOptions = options
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        // The selection starts a new PIP; there is no running stream whose content could be swapped.
        configuration.allowsChangingSelectedContent = false
        configuration.excludedBundleIDs = [Bundle.main.bundleIdentifier ?? EkranApp.bundleIdentifier]
        // Also by window number, for runs outside the app bundle.
        configuration.excludedWindowIDs = NSApp.windows.map(\.windowNumber).filter { $0 > 0 }
        picker.defaultConfiguration = configuration
        if !isActive {
            picker.add(self)
            picker.isActive = true
            isActive = true
        }
        Log.info(StreamLog.category, "Presenting the system window picker")
        picker.present()
    }

    /// Deactivates the picker (also at quit). Streams started from a picked window keep running.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        pendingOptions = nil
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
    }

    // MARK: SCContentSharingPickerObserver (any thread)

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            Log.info(StreamLog.category, "Window picker cancelled")
            self.deactivate()
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        // Updates for an existing stream are not offered (allowsChangingSelectedContent is off).
        guard stream == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            let options = self.pendingOptions
            self.deactivate()
            self.onPick?(filter, options)
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            Log.error(StreamLog.category, "The system window picker could not be shown: \(StreamError.logDescription(error))")
            self.deactivate()
            self.onFailure?(error)
        }
    }
}

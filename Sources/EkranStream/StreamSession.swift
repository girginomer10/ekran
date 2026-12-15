import AppKit
import QuartzCore
import ScreenCaptureKit
import EkranCore

/// Receives session lifecycle events (implemented by StreamService). Main thread.
protocol StreamSessionOwner: AnyObject {
    /// Phase, options, source display, title or measured FPS changed: republish.
    func sessionDidChange(_ session: StreamSession)
    /// The session failed for good; its window is already closed.
    func session(_ session: StreamSession, didFailWith error: Error, message: String)
    /// The session ended for a non-error reason (source unplugged, window closed, stopped from the system UI…).
    /// `osdText`, when set, is also shown on screen: the PIP vanished without the user doing anything in Ekran.
    func session(_ session: StreamSession, didEndWithNotice notice: String, osdText: String?)
    /// The user closed the window.
    func sessionDidRequestClose(_ session: StreamSession)
    /// The user changed options from the window UI.
    func session(_ session: StreamSession, didRequest options: PIPOptions)
}

/// One PIP window (of a display or of a single window) or full-screen stream: owns the presenting window and the
/// capture engine. Main thread only.
final class StreamSession {
    enum Phase {
        case starting, running, restarting, stopped, failed
    }

    /// Whether a session can go on after displays were reconfigured.
    enum Availability {
        case available
        /// No active display shows the source's picture.
        case sourceMissing
        /// The target display is gone.
        case targetMissing
        /// A full-screen stream would now cover its own source (e.g. the target started mirroring the source).
        case sourceIsTarget
    }

    let id: UUID
    /// Display sessions: the display being captured — always the canonical capture display
    /// (DisplayQuery.captureSource(for:)). It changes while the session runs when the physical source gains or loses a
    /// mirror master, e.g. HiDPI turned on or off. Window sessions: the display the window was on when it started.
    private(set) var sourceDisplay: DisplayID
    /// Display sessions: the physical display whose picture is shown (a HiDPI helper maps to its panel).
    let physicalSource: DisplayID
    /// Window sessions: the captured window.
    private(set) var window: WindowSource?
    /// Full-screen streams: the display to cover, as the user knows it (physical; published as targetDisplayID).
    let target: DisplayID?
    private(set) var sourceName: String
    let targetName: String?
    private(set) var options: PIPOptions
    private(set) var phase: Phase = .starting
    private(set) var errorMessage: String?
    private(set) var measuredFPS: Double?
    weak var owner: StreamSessionOwner?

    private let presenter: StreamPresenter
    private var engine: CaptureEngine?
    /// Bumped whenever capture is torn down; asynchronous callbacks from older attempts are ignored.
    private var generation = 0
    private var geometry: SourceGeometry
    private var pointPixelScale: CGFloat
    private var appliedSettings: CaptureSettings?
    private var updateInFlight = false
    private var recoveryAttempts: [Date] = []
    private var pendingRestart: DispatchWorkItem?
    private var lastRateSample = CACurrentMediaTime()
    private let resizeDebouncer = Debouncer(delay: 0.25)

    private static let maxRecoveryAttempts = 3
    private static let recoveryWindow: TimeInterval = 60
    /// How long a display session whose source left the active list waits for the reconfiguration to settle.
    private static let sourceSettleDelay: TimeInterval = 2

    var isPIP: Bool { target == nil }
    var isWindowSession: Bool { window != nil }
    var isLive: Bool { phase == .starting || phase == .running || phase == .restarting }
    var context: String { isPIP ? "Picture in Picture" : "Display streaming" }
    /// Full-screen streams: the screen the cover window is on (the target's capture display).
    var coveredDisplay: DisplayID? { target.map { DisplayQuery.resolvedCaptureSource(for: $0) } }

    /// Published state. `isLive` includes .starting (window open, capture not started yet), so duplicate checks and
    /// toggles elsewhere see a PIP that is still connecting, as liveSessions() here does.
    var info: StreamSessionInfo {
        StreamSessionInfo(id: id, sourceDisplayID: sourceDisplay, targetDisplayID: target, options: options,
                          isRunning: phase == .running || phase == .restarting,
                          measuredFPS: phase == .running ? measuredFPS : nil,
                          error: errorMessage, sourceWindowID: window?.windowID, sourceTitle: window?.title,
                          isLive: isLive)
    }

    /// One-line description for the PIP context menu.
    var statusText: String {
        var parts = [sourceName, "\(Int(geometry.pointSize.width.rounded())) × \(Int(geometry.pointSize.height.rounded()))"]
        switch phase {
        case .running:
            if let fps = measuredFPS { parts.append("\(Int(fps.rounded())) fps") }
        case .starting, .restarting:
            parts.append("connecting…")
        case .stopped, .failed:
            break
        }
        return parts.joined(separator: " · ")
    }

    /// A display session: `display` is the canonical capture display, `physical` the display the user knows.
    convenience init(id: UUID, display: DisplayID, physical: DisplayID, target: DisplayID?, options: PIPOptions,
                     geometry: SourceGeometry, cascadeIndex: Int) {
        self.init(id: id, sourceDisplay: display, physicalSource: physical, window: nil, target: target,
                  name: DisplayQuery.name(for: physical), options: options, geometry: geometry, cascadeIndex: cascadeIndex)
    }

    /// A single-window PIP session; `display` is the display the window is on.
    convenience init(id: UUID, window: WindowSource, display: DisplayID, options: PIPOptions, geometry: SourceGeometry,
                     cascadeIndex: Int) {
        self.init(id: id, sourceDisplay: display, physicalSource: display, window: window, target: nil,
                  name: window.title, options: options, geometry: geometry, cascadeIndex: cascadeIndex)
    }

    private init(id: UUID, sourceDisplay: DisplayID, physicalSource: DisplayID, window: WindowSource?, target: DisplayID?,
                 name: String, options: PIPOptions, geometry: SourceGeometry, cascadeIndex: Int) {
        let displayedSize = geometry.displayedSize(for: options)
        self.id = id
        self.sourceDisplay = sourceDisplay
        self.physicalSource = physicalSource
        self.window = window
        self.target = target
        self.options = options
        self.geometry = geometry
        pointPixelScale = geometry.scale
        sourceName = name
        targetName = target.map { DisplayQuery.name(for: $0) }
        if let target {
            presenter = FullScreenStreamController(target: target, title: StreamSession.presenterTitle(name, isPIP: false))
        } else {
            presenter = PIPWindowController(title: StreamSession.presenterTitle(name, isPIP: true), source: sourceDisplay,
                                            sourceSize: displayedSize, options: options, cascadeIndex: cascadeIndex,
                                            capturesWindow: window != nil)
        }
        presenter.delegate = self
        presenter.apply(options: options, sourceSize: displayedSize)
        presenter.contentView.setPlaceholder("Connecting to \(name)…")
    }

    private static func presenterTitle(_ name: String, isPIP: Bool) -> String {
        isPIP ? "PIP — \(name)" : "Stream — \(name)"
    }

    // MARK: Lifecycle

    func start() {
        presenter.show()
        beginCapture()
    }

    func stop() {
        guard phase != .stopped else { return }
        phase = .stopped
        measuredFPS = nil
        tearDownCapture()
        presenter.close()
    }

    /// Applies new (sanitized) options: window changes immediately, capture changes via updateConfiguration.
    func apply(options newOptions: PIPOptions) {
        guard isLive else { return }
        options = newOptions
        presenter.apply(options: newOptions, sourceSize: geometry.displayedSize(for: newOptions))
        syncCaptureSettings()
    }

    /// Displays were reconfigured: follow the source's picture to another capture display, mode/rotation changes of
    /// the source, the target's frame, and (window sessions) the window's display.
    func displayConfigurationDidChange() {
        guard isLive else { return }
        presenter.displayConfigurationDidChange()
        if window != nil {
            if refreshWindowState() { owner?.sessionDidChange(self) }
            return
        }
        if let display = currentCaptureDisplay(), display != sourceDisplay {
            // beginCapture switches to the new display.
            restartCapture(reason: "the picture of \(sourceName) is now on display \(display)")
            return
        }
        guard let current = SourceGeometry.current(for: sourceDisplay) else { return }
        if current.differs(from: geometry) {
            geometry = current
            pointPixelScale = current.scale
            presenter.apply(options: options, sourceSize: current.displayedSize(for: options))
            restartCapture(reason: "source changed to \(Int(current.pointSize.width))×\(Int(current.pointSize.height)) pt @\(current.scale)x, rotation \(current.rotation)°")
        } else {
            syncCaptureSettings()
        }
    }

    /// After sleep/wake a stream can silently stop producing frames: rebuild it (the last frame stays visible).
    func refreshCaptureAfterWake() {
        guard phase == .running else { return }
        restartCapture(reason: "system woke from sleep")
    }

    /// Samples the frame counter. Returns true when the published FPS changed.
    @discardableResult
    func sampleFrameRate(now: CFTimeInterval) -> Bool {
        guard phase == .running, let engine else { return false }
        let elapsed = now - lastRateSample
        guard elapsed >= 0.25 else { return false }
        let frames = engine.relay.takeFrameCount()
        lastRateSample = now
        let fps = (Double(frames) / elapsed * 10).rounded() / 10
        guard fps != measuredFPS else { return false }
        measuredFPS = fps
        return true
    }

    // MARK: Source tracking

    /// Display sessions: the display that shows the physical source's picture right now — its HiDPI helper or mirror
    /// master, else the display itself — or the current capture display while the mapping is still settling; nil when
    /// neither is active.
    func currentCaptureDisplay() -> DisplayID? {
        if let display = DisplayQuery.activeCaptureSource(for: physicalSource) { return display }
        return DisplayQuery.isActive(sourceDisplay) ? sourceDisplay : nil
    }

    /// Whether the session can go on with the current display configuration.
    func availability() -> Availability {
        var capture = sourceDisplay
        if window == nil {
            guard let current = currentCaptureDisplay() else { return .sourceMissing }
            capture = current
        }
        if let target {
            guard let covered = DisplayQuery.activeCaptureSource(for: target) else { return .targetMissing }
            if window == nil, covered == capture { return .sourceIsTarget }
        }
        return .available
    }

    /// Window sessions: follows the captured window's size, display scale, title and lifetime (about once a second,
    /// and after display changes). Ends the session when the window is gone. Returns true when the published info
    /// changed.
    @discardableResult
    func refreshWindowState() -> Bool {
        guard isLive, var window, window.isTrackable else { return false }
        guard let snapshot = WindowQuery.snapshot(of: window.windowID) else {
            endBecauseWindowClosed()
            return false
        }
        var changed = false
        // Without a reported title (no permission right now) keep the last known one.
        if snapshot.title != nil {
            let title = snapshot.displayTitle
            if title != window.title {
                window.title = title
                self.window = window
                sourceName = title
                presenter.setTitle(Self.presenterTitle(title, isPIP: true))
                changed = true
            }
        }
        let current = WindowQuery.geometry(for: snapshot.bounds)
        if current.differs(from: geometry) {
            // The window filter follows the window by itself: only the output size (and the PIP's shape) change.
            geometry = current
            pointPixelScale = current.scale
            presenter.apply(options: options, sourceSize: current.displayedSize(for: options))
            syncCaptureSettings()
        }
        return changed
    }

    /// Display sessions: moves the capture to the display that currently shows the physical source's picture (its
    /// HiDPI helper after HiDPI was turned on, the panel itself after it was turned off, a new mirror master…).
    private func followCaptureDisplay() {
        guard window == nil, let display = currentCaptureDisplay(), display != sourceDisplay else { return }
        Log.info(StreamLog.category, "\(context) of \(sourceName) now captures display \(display) (was \(sourceDisplay))")
        sourceDisplay = display
        presenter.sourceDisplayDidChange(display)
        if let current = SourceGeometry.current(for: display) {
            geometry = current
            pointPixelScale = current.scale
            presenter.apply(options: options, sourceSize: current.displayedSize(for: options))
        }
        owner?.sessionDidChange(self)
    }

    /// Fresh geometry of what is captured; nil when unknown (keep the current one).
    private func currentGeometry() -> SourceGeometry? {
        guard let window else { return SourceGeometry.current(for: sourceDisplay) }
        return WindowQuery.snapshot(of: window.windowID).map { WindowQuery.geometry(for: $0.bounds) }
    }

    // MARK: Capture

    private func tearDownCapture() {
        generation += 1
        pendingRestart?.cancel()
        pendingRestart = nil
        resizeDebouncer.cancel()
        engine?.shutdown()
        engine = nil
        appliedSettings = nil
        updateInFlight = false
    }

    private func beginCapture() {
        tearDownCapture()
        let requested = generation
        guard let window else {
            followCaptureDisplay()
            requestDisplayContent(onScreenWindowsOnly: true, generation: requested)
            return
        }
        if let filter = window.pickedFilter {
            startCapture(filter: filter, generation: requested)
        } else {
            requestWindowContent(windowID: window.windowID, generation: requested)
        }
    }

    private func requestDisplayContent(onScreenWindowsOnly: Bool, generation requested: Int) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: onScreenWindowsOnly) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, self.generation == requested, self.isLive else { return }
                if let error {
                    self.captureDidFail(error)
                    return
                }
                guard let content else {
                    self.captureDidFail(StreamError.noShareableContent)
                    return
                }
                let pid = ProcessInfo.processInfo.processIdentifier
                let ownApplication = content.applications.first { $0.processID == pid }
                if ownApplication == nil, onScreenWindowsOnly {
                    // Ekran is only listed while it owns a listed window; ask again including off-screen
                    // windows so the whole app can be excluded from the capture.
                    self.requestDisplayContent(onScreenWindowsOnly: false, generation: requested)
                    return
                }
                self.startDisplayCapture(content: content, ownApplication: ownApplication, generation: requested)
            }
        }
    }

    private func startDisplayCapture(content: SCShareableContent, ownApplication: SCRunningApplication?, generation requested: Int) {
        guard let display = content.displays.first(where: { $0.displayID == sourceDisplay }) else {
            captureDidFail(StreamError.displayNotCapturable(sourceName))
            return
        }
        // Exclude every Ekran window (PIP windows, stream covers, overlays, OSD) so the capture never
        // shows itself recursively.
        let filter: SCContentFilter
        if let ownApplication {
            filter = SCContentFilter(display: display, excludingApplications: [ownApplication], exceptingWindows: [])
        } else {
            let pid = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == pid }
            filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            Log.warning(StreamLog.category, "Ekran is not listed by ScreenCaptureKit; excluding \(ownWindows.count) own window(s) instead")
        }
        startCapture(filter: filter, generation: requested)
    }

    private func requestWindowContent(windowID: CGWindowID, generation requested: Int) {
        // Off-screen windows too: the window may be minimized or on another Space.
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, self.generation == requested, self.isLive else { return }
                if let error {
                    self.captureDidFail(error)
                    return
                }
                guard let scWindow = content?.windows.first(where: { $0.windowID == windowID }) else {
                    self.captureDidFail(StreamError.windowNotCapturable(self.sourceName))
                    return
                }
                // A desktop-independent window filter keeps following the window across displays and Spaces.
                self.startCapture(filter: SCContentFilter(desktopIndependentWindow: scWindow), generation: requested)
            }
        }
    }

    private func startCapture(filter: SCContentFilter, generation requested: Int) {
        if let current = currentGeometry(), current.differs(from: geometry) {
            geometry = current
            presenter.apply(options: options, sourceSize: current.displayedSize(for: options))
        }
        let filterScale = CGFloat(filter.pointPixelScale)
        pointPixelScale = filterScale > 0 ? filterScale : geometry.scale

        let settings = desiredCaptureSettings()
        let engine = CaptureEngine(label: id.uuidString)
        engine.relay.attach(to: presenter.contentView.videoView.videoLayer)
        engine.relay.onFirstFrame = { [weak self] in
            self?.presenter.contentView.setPlaceholder(nil)
        }
        engine.onStop = { [weak self, weak engine] error in
            guard let self, let engine, self.engine === engine else { return }
            self.streamDidStop(error)
        }
        self.engine = engine
        engine.start(filter: filter, configuration: settings.makeConfiguration()) { [weak self, weak engine] error in
            guard let self, let engine, self.generation == requested, self.engine === engine, self.isLive else { return }
            if let error {
                self.captureDidFail(error)
                return
            }
            let wasRestart = self.phase == .restarting
            self.appliedSettings = settings
            self.phase = .running
            self.errorMessage = nil
            self.lastRateSample = CACurrentMediaTime()
            _ = engine.relay.takeFrameCount()
            Log.info(StreamLog.category, "\(self.context) \(wasRestart ? "restarted" : "started"): \(self.sourceName)\(self.targetName.map { " → \($0)" } ?? "") at \(settings.width)×\(settings.height) px, \(settings.frameRate) fps")
            self.owner?.sessionDidChange(self)
            self.syncCaptureSettings()
        }
    }

    /// What the stream should be configured with right now.
    private func desiredCaptureSettings() -> CaptureSettings {
        let cropRect = geometry.cropRect(options.crop)
        let native = CGSize(width: cropRect.width * pointPixelScale, height: cropRect.height * pointPixelScale)
        var output = native
        // PIP windows follow the option. A full-screen stream can never show more pixels than its target
        // display has, so it is always capped there (avoids e.g. 7680×4320 frames for a 4K HiDPI virtual screen).
        if !options.captureAtNativeResolution || !isPIP {
            // Capture only as many pixels as the window can show (in source orientation), never more than native.
            let available = presenter.availablePixelSize
            let unrotated = options.isRotatedSideways ? CGSize(width: available.height, height: available.width) : available
            if unrotated.isUsable, native.isUsable {
                let widthFactor = unrotated.width / native.width
                let heightFactor = unrotated.height / native.height
                // An aspect-fit picture is limited by the tighter side; a stretched one (Keep Aspect Ratio off)
                // fills both, so capture enough for the looser side.
                let fill = options.keepAspectRatio ? min(widthFactor, heightFactor) : max(widthFactor, heightFactor)
                let factor = min(fill, 1)
                output = CGSize(width: native.width * factor, height: native.height * factor)
            }
        }
        let size = CaptureSettings.outputSize(for: output)
        return CaptureSettings(width: size.width, height: size.height,
                               sourceRect: options.crop.isFull ? nil : cropRect,
                               // Nobody can see a minimized or covered window: keep the stream alive at 1 fps.
                               frameRate: presenter.isHidden ? 1 : options.frameRate,
                               showsCursor: options.showsCursor,
                               bestResolution: options.captureAtNativeResolution)
    }

    /// Brings the running stream in line with `desiredCaptureSettings()` (one update at a time).
    private func syncCaptureSettings() {
        guard phase == .running, let engine, !updateInFlight else { return }
        let desired = desiredCaptureSettings()
        guard desired != appliedSettings else { return }
        updateInFlight = true
        let requested = generation
        engine.update(configuration: desired.makeConfiguration()) { [weak self, weak engine] error in
            guard let self, let engine, self.generation == requested, self.engine === engine else { return }
            self.updateInFlight = false
            if let error {
                Log.error(StreamLog.category, "Updating the capture configuration failed: \(StreamError.logDescription(error))")
                self.restartCapture(reason: "configuration update failed")
                return
            }
            self.appliedSettings = desired
            Log.debug(StreamLog.category, "Capture reconfigured: \(desired.width)×\(desired.height) px, \(desired.frameRate) fps, cursor \(desired.showsCursor)")
            // Apply anything that changed while the update was in flight.
            self.syncCaptureSettings()
        }
    }

    /// Rebuilds the stream (new shareable content, filter and configuration); the last frame stays visible.
    private func restartCapture(reason: String) {
        guard isLive else { return }
        Log.info(StreamLog.category, "Restarting capture of \(sourceName): \(reason)")
        if phase == .running {
            phase = .restarting
            owner?.sessionDidChange(self)
        }
        beginCapture()
    }

    /// Starting (or restarting) the stream failed.
    private func captureDidFail(_ error: Error) {
        guard isLive, !(error is CancellationError) else { return }
        Log.error(StreamLog.category, "\(context) of \(sourceName) could not start: \(StreamError.logDescription(error))")
        guard phase == .restarting else {
            fail(with: error)
            return
        }
        if let window {
            if window.isTrackable, WindowQuery.snapshot(of: window.windowID) == nil {
                endBecauseWindowClosed()
                return
            }
            if StreamError.isTransient(error), consumeRecoveryAttempt() {
                scheduleRestart(after: 1.5)
                return
            }
            if Self.meansWindowUnavailable(error) {
                endBecauseWindowUncapturable()
                return
            }
            fail(with: error)
            return
        }
        guard let display = currentCaptureDisplay() else {
            // The source's display is gone or still being reconfigured (e.g. HiDPI turned on).
            if consumeRecoveryAttempt() {
                scheduleSourceCheck()
            } else {
                endBecauseSourceDisconnected()
            }
            return
        }
        if display != sourceDisplay {
            // The picture moved on while restarting: follow it (beginCapture switches displays).
            beginCapture()
            return
        }
        if StreamError.isTransient(error), consumeRecoveryAttempt() {
            scheduleRestart(after: 1.5)
            return
        }
        fail(with: error)
    }

    /// A running stream stopped by itself (SCStreamDelegate).
    private func streamDidStop(_ error: Error) {
        guard isLive else { return }
        Log.error(StreamLog.category, "\(context) of \(sourceName) stopped: \(StreamError.logDescription(error))")
        tearDownCapture()
        if StreamError.code(of: error) == StreamError.Code.userStopped {
            owner?.session(self, didEndWithNotice: "\(context) of “\(sourceName)” was stopped from the macOS screen sharing controls.",
                           osdText: nil)
            return
        }
        if let window {
            if window.isTrackable, WindowQuery.snapshot(of: window.windowID) == nil {
                endBecauseWindowClosed()
                return
            }
        } else {
            guard let display = currentCaptureDisplay() else {
                // The source left the active display list. It may be getting mirrored (HiDPI being turned on, a
                // mirror set being formed): let the reconfiguration settle, then follow the picture or end the session.
                phase = .restarting
                owner?.sessionDidChange(self)
                scheduleSourceCheck()
                return
            }
            if display != sourceDisplay {
                // The source's picture moved to another display (e.g. HiDPI turned on): follow it.
                phase = .restarting
                owner?.sessionDidChange(self)
                beginCapture()
                return
            }
        }
        if StreamError.isTransient(error), consumeRecoveryAttempt() {
            phase = .restarting
            owner?.sessionDidChange(self)
            scheduleRestart(after: 1.0)
            return
        }
        fail(with: error)
    }

    private func fail(with error: Error) {
        let message = StreamError.message(for: error)
        tearDownCapture()
        phase = .failed
        errorMessage = message
        measuredFPS = nil
        presenter.close()
        owner?.session(self, didFailWith: error, message: message)
    }

    private func scheduleRestart(after delay: TimeInterval) {
        pendingRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isLive else { return }
            self.beginCapture()
        }
        pendingRestart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Display sessions whose source is not active: after the reconfiguration had a moment to settle, resume on the
    /// display that now shows the source's picture, or end the session when there is none.
    private func scheduleSourceCheck() {
        pendingRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isLive else { return }
            if self.currentCaptureDisplay() != nil {
                self.beginCapture()
            } else {
                self.endBecauseSourceDisconnected()
            }
        }
        pendingRestart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sourceSettleDelay, execute: item)
    }

    private func consumeRecoveryAttempt() -> Bool {
        let now = Date()
        recoveryAttempts.removeAll { now.timeIntervalSince($0) > Self.recoveryWindow }
        guard recoveryAttempts.count < Self.maxRecoveryAttempts else { return false }
        recoveryAttempts.append(now)
        return true
    }

    /// ScreenCaptureKit no longer offers the window (it closed, or its app made it uncapturable).
    private static func meansWindowUnavailable(_ error: Error) -> Bool {
        if let streamError = error as? StreamError, case .windowNotCapturable = streamError { return true }
        guard let code = StreamError.code(of: error) else { return false }
        return code == StreamError.Code.noWindowList || code == StreamError.Code.noCaptureSource
    }

    // MARK: Endings

    private func endBecauseWindowClosed() {
        owner?.session(self, didEndWithNotice: "Picture in Picture of “\(sourceName)” ended: the window was closed.",
                       osdText: "Picture in Picture ended: the window was closed.")
    }

    private func endBecauseWindowUncapturable() {
        owner?.session(self, didEndWithNotice: "Picture in Picture of “\(sourceName)” ended: the window can no longer be captured.",
                       osdText: "Picture in Picture ended: the window can no longer be captured.")
    }

    private func endBecauseSourceDisconnected() {
        owner?.session(self, didEndWithNotice: "\(context) stopped: “\(sourceName)” was disconnected.", osdText: nil)
    }
}

// MARK: - StreamPresenterDelegate

extension StreamSession: StreamPresenterDelegate {
    func presenterDidRequestClose(_ presenter: StreamPresenter) {
        owner?.sessionDidRequestClose(self)
    }

    func presenterAvailableSizeDidChange(_ presenter: StreamPresenter) {
        // Only window-sized captures (and full-screen streams, which are capped to their target) depend on it.
        guard isLive, !options.captureAtNativeResolution || !isPIP else { return }
        resizeDebouncer.call { [weak self] in self?.syncCaptureSettings() }
    }

    func presenterVisibilityDidChange(_ presenter: StreamPresenter) {
        syncCaptureSettings()
    }

    func presenter(_ presenter: StreamPresenter, didRequest options: PIPOptions) {
        owner?.session(self, didRequest: options)
    }

    func presenterStatusText(_ presenter: StreamPresenter) -> String? {
        statusText
    }
}

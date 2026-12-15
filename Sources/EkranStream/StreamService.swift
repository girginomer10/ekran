import AppKit
import Combine
import CoreGraphics
import QuartzCore
import ScreenCaptureKit
import EkranCore

/// Picture in Picture windows (of a display or of a single window) and full-screen display streaming ("teleport"),
/// built on ScreenCaptureKit.
///
/// Display sources are canonicalized: a mirrored panel — a HiDPI-mirrored one above all — has no picture of its own,
/// so it is captured through its HiDPI helper or mirror master (DisplayQuery.captureSource(for:), the same rule as
/// AppState.captureSource(for:)). Sessions publish that capture display as sourceDisplayID and follow the panel when
/// HiDPI is turned on or off while they run. Full-screen covers go on the screen the target actually shows.
///
/// Threading: every public method may be called from any thread. Session state, windows and AppState
/// updates live on the main thread; frames arrive on one serial queue per session and reach the main
/// thread already coalesced (see FrameRelay), so a busy main thread never builds a frame backlog.
public final class StreamService: StreamServicing {
    private static let screenRecordingSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    /// How long a failed session stays in AppState (with its error) before it is removed.
    private static let failedSessionLinger: TimeInterval = 10
    /// How long the permission is polled after a request (the user may grant it in System Settings).
    private static let permissionPollDuration: TimeInterval = 120
    private static let pipContext = "Picture in Picture"
    private static let streamContext = "Display streaming"

    // Main-thread state.
    private var sessions: [UUID: StreamSession] = [:]
    private var sessionOrder: [UUID] = []
    private var cancellables = Set<AnyCancellable>()
    private var observersInstalled = false
    private var heartbeat: Timer?
    private var heartbeatTicks = 0
    private var permissionPollDeadline: Date?
    private var lastPermissionState: Bool?
    private var windowPicker: WindowPickerCoordinator?
    private let reconcileDebouncer = Debouncer(delay: 0.5)
    /// Displays need a moment after wake before they can be captured again.
    private let wakeDebouncer = Debouncer(delay: 2.0)
    private let escapeMonitor = EscapeSequenceMonitor()

    public init() {}

    // MARK: EkranService

    public func start() {
        MainThread.run {
            self.installObserversIfNeeded()
            let granted = self.refreshPermissionState()
            self.publishSessions()
            Log.info(StreamLog.category, "Stream service started (Screen Recording permission \(granted ? "granted" : "not granted"))")
        }
    }

    public func stop() {
        MainThread.run {
            self.stopAll()
            self.windowPicker?.deactivate()
            self.heartbeat?.invalidate()
            self.heartbeat = nil
            self.permissionPollDeadline = nil
            self.reconcileDebouncer.cancel()
            self.wakeDebouncer.cancel()
            self.cancellables.removeAll()
            self.observersInstalled = false
            self.escapeMonitor.setEnabled(false)
            Log.info(StreamLog.category, "Stream service stopped")
        }
    }

    // MARK: Permission

    public var hasScreenCapturePermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func requestScreenCapturePermission() {
        MainThread.run {
            let granted = CGRequestScreenCaptureAccess()
            self.refreshPermissionState(known: granted)
            guard !granted else { return }
            Log.info(StreamLog.category, "Screen Recording permission missing; opening System Settings")
            self.openScreenRecordingSettings()
            self.permissionPollDeadline = Date().addingTimeInterval(Self.permissionPollDuration)
            self.updateHeartbeat()
        }
    }

    // MARK: Display sessions

    @discardableResult
    public func startPIP(source: DisplayID, options: PIPOptions?) -> UUID? {
        let context = Self.pipContext
        guard preflight(source: source, context: context) else { return nil }
        let id = UUID()
        MainThread.run { self.launchDisplaySession(id: id, source: source, target: nil, options: options, context: context) }
        return id
    }

    @discardableResult
    public func startStream(source: DisplayID, target: DisplayID, options: PIPOptions?) -> UUID? {
        let context = Self.streamContext
        // Compare what the two displays actually show: a display cannot be streamed onto itself, onto its HiDPI
        // helper or onto a display of its mirror set.
        guard DisplayQuery.resolvedCaptureSource(for: source) != DisplayQuery.resolvedCaptureSource(for: target) else {
            AppState.shared.report(StreamError.sameSourceAndTarget, context: context)
            return nil
        }
        guard preflight(source: source, context: context) else { return nil }
        guard DisplayQuery.activeCaptureSource(for: target) != nil else {
            MainThread.run {
                let name = DisplayQuery.name(for: DisplayQuery.physicalDisplay(for: target))
                AppState.shared.report(StreamError.targetUnavailable(name), context: context)
            }
            return nil
        }
        let id = UUID()
        MainThread.run { self.launchDisplaySession(id: id, source: source, target: target, options: options, context: context) }
        return id
    }

    public func stop(_ sessionID: UUID) {
        MainThread.run {
            guard let session = self.sessions[sessionID] else { return }
            session.stop()
            self.removeSession(sessionID)
            Log.info(StreamLog.category, "\(session.context) of \(session.sourceName) stopped")
        }
    }

    public func stopAll() {
        MainThread.run {
            guard !self.sessions.isEmpty else { return }
            let all = self.sessionOrder.compactMap { self.sessions[$0] }
            all.forEach { $0.stop() }
            self.sessions.removeAll()
            self.sessionOrder.removeAll()
            self.publishSessions()
            self.updateHeartbeat()
            self.updateEscapeMonitor()
            Log.info(StreamLog.category, "Stopped \(all.count) stream session(s)")
        }
    }

    @discardableResult
    public func togglePIP(source: DisplayID) -> PIPToggleOutcome {
        // The outcome depends on main-thread session state: from another thread this waits for the main thread.
        MainThread.sync { () -> PIPToggleOutcome in
            // Sessions record the capture display, so a panel and its HiDPI helper (or mirror master) toggle the
            // same PIP. Window PIPs are not display PIPs. Live includes starting: a second toggle while the first PIP
            // is still connecting closes it instead of opening another window.
            let capture = DisplayQuery.resolvedCaptureSource(for: source)
            let existing = self.liveSessions().filter { $0.isPIP && !$0.isWindowSession && $0.sourceDisplay == capture }
            guard existing.isEmpty else {
                existing.forEach { self.stop($0.id) }
                return .stopped
            }
            // On the main thread startPIP launches inline, so the session is registered (and starting) by now unless
            // starting failed (the error is already reported).
            guard let id = self.startPIP(source: source, options: nil), self.sessions[id]?.isLive == true else {
                return .failed
            }
            return .started
        }
    }

    public func updateOptions(_ options: PIPOptions, for sessionID: UUID) {
        MainThread.run {
            guard let session = self.sessions[sessionID], session.isLive else { return }
            let sanitized = options.sanitized()
            guard sanitized != session.options else { return }
            session.apply(options: sanitized)
            self.publishSessions()
        }
    }

    // MARK: Window sessions

    public func listCapturableWindows(completion: @escaping ([CapturableWindowInfo]) -> Void) {
        // Only a query: no permission prompt from here (starting a PIP asks).
        guard CGPreflightScreenCaptureAccess() else {
            Log.info(StreamLog.category, "Window list unavailable: Screen Recording permission missing")
            DispatchQueue.main.async { completion([]) }
            return
        }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            if let error {
                Log.error(StreamLog.category, "Listing capturable windows failed: \(StreamError.logDescription(error))")
            }
            // Built on ScreenCaptureKit's queue, off the main thread.
            let windows = content.map { WindowQuery.capturableWindows(in: $0) } ?? []
            DispatchQueue.main.async { completion(windows) }
        }
    }

    @discardableResult
    public func startWindowPIP(windowID: UInt32, options: PIPOptions?) -> UUID? {
        let context = Self.pipContext
        guard preflightPermission(context: context) else { return nil }
        guard let snapshot = WindowQuery.snapshot(of: windowID) else {
            AppState.shared.report(StreamError.windowUnavailable, context: context)
            return nil
        }
        guard snapshot.ownerPID != ProcessInfo.processInfo.processIdentifier else {
            AppState.shared.report(StreamError.ownWindow, context: context)
            return nil
        }
        let id = UUID()
        MainThread.run {
            let window = WindowSource(windowID: windowID, title: snapshot.displayTitle, pickedFilter: nil)
            self.launchWindowSession(id: id, window: window, bounds: snapshot.bounds,
                                     geometry: WindowQuery.geometry(for: snapshot.bounds), options: options)
        }
        return id
    }

    public func pickWindowForPIP(options: PIPOptions?) {
        guard preflightPermission(context: Self.pipContext) else { return }
        MainThread.run {
            self.installObserversIfNeeded()
            self.makeWindowPicker().present(options: options)
        }
    }

    // MARK: Session management (main thread)

    /// Checks that can run on any thread before a display session ID is handed out.
    private func preflight(source: DisplayID, context: String) -> Bool {
        guard preflightPermission(context: context) else { return false }
        guard DisplayQuery.activeCaptureSource(for: source) != nil else {
            MainThread.run {
                let name = DisplayQuery.name(for: DisplayQuery.physicalDisplay(for: source))
                AppState.shared.report(StreamError.sourceUnavailable(name), context: context)
            }
            return false
        }
        return true
    }

    /// Screen Recording permission: reports and requests it when missing. Any thread.
    private func preflightPermission(context: String) -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            Log.info(StreamLog.category, "\(context) refused: Screen Recording permission missing")
            AppState.shared.report(StreamError.permissionMissing, context: context)
            requestScreenCapturePermission()
            return false
        }
        return true
    }

    /// Starts a PIP (target nil) or full-screen stream of `source`, which may be any display the user knows: it is
    /// captured through its capture display. `target` is covered on the screen it shows.
    private func launchDisplaySession(id: UUID, source: DisplayID, target requestedTarget: DisplayID?, options: PIPOptions?,
                                      context: String) {
        installObserversIfNeeded()
        // Re-validate on the main thread (with the HiDPI mapping): the call may have come from another thread.
        guard let capture = DisplayQuery.activeCaptureSource(for: source), let geometry = SourceGeometry.current(for: capture) else {
            AppState.shared.report(StreamError.sourceUnavailable(DisplayQuery.name(for: DisplayQuery.physicalDisplay(for: source))),
                                   context: context)
            return
        }
        let physical = DisplayQuery.physicalDisplay(for: capture)
        var target: DisplayID?
        if let requestedTarget {
            let physicalTarget = DisplayQuery.physicalDisplay(for: requestedTarget)
            guard let covered = DisplayQuery.activeCaptureSource(for: physicalTarget) else {
                AppState.shared.report(StreamError.targetUnavailable(DisplayQuery.name(for: physicalTarget)), context: context)
                return
            }
            guard covered != capture else {
                AppState.shared.report(StreamError.sameSourceAndTarget, context: context)
                return
            }
            // One stream per screen: a new stream replaces the one already covering it.
            for existing in liveSessions() where existing.coveredDisplay == covered {
                Log.info(StreamLog.category, "Replacing the stream on \(existing.targetName ?? "display \(covered)")")
                existing.stop()
                removeSession(existing.id, publish: false)
            }
            target = physicalTarget
        }

        // A new attempt supersedes failed entries for the same source/target still shown with their error.
        for stale in sessionOrder.compactMap({ sessions[$0] })
        where stale.phase == .failed && !stale.isWindowSession && stale.sourceDisplay == capture && stale.target == target {
            removeSession(stale.id, publish: false)
        }

        let resolved = (options ?? SettingsStore.shared.settings.pip).sanitized()
        let session = StreamSession(id: id, display: capture, physical: physical, target: target, options: resolved,
                                    geometry: geometry, cascadeIndex: liveSessions().filter(\.isPIP).count)
        register(session)

        if let targetName = session.targetName {
            Log.info(StreamLog.category, "Streaming \(session.sourceName) (display \(capture)) to \(targetName)")
            let escapeHint = EscapeSequenceMonitor.worksInBackground ? " or press Esc three times" : ""
            AppState.shared.notify("Streaming “\(session.sourceName)” to “\(targetName)”. Stop it from the Ekran menu\(escapeHint).")
        } else {
            Log.info(StreamLog.category, "Opening Picture in Picture for \(session.sourceName) (display \(capture))")
        }
    }

    /// Starts a PIP of one window. `bounds` (global CG points) decide the source display; `geometry` the initial shape.
    private func launchWindowSession(id: UUID, window: WindowSource, bounds: CGRect, geometry: SourceGeometry,
                                     options: PIPOptions?) {
        installObserversIfNeeded()
        if window.isTrackable {
            for stale in sessionOrder.compactMap({ sessions[$0] })
            where stale.phase == .failed && stale.window?.windowID == window.windowID {
                removeSession(stale.id, publish: false)
            }
        }
        let display = WindowQuery.display(containing: bounds) ?? CGMainDisplayID()
        let resolved = (options ?? SettingsStore.shared.settings.pip).sanitized()
        let session = StreamSession(id: id, window: window, display: display, options: resolved, geometry: geometry,
                                    cascadeIndex: liveSessions().filter(\.isPIP).count)
        register(session)
        Log.info(StreamLog.category, "Opening Picture in Picture for the window “\(window.title)” (window \(window.windowID), display \(display))")
    }

    /// The user picked a window in the system content picker.
    private func launchPickedWindowSession(filter: SCContentFilter, options: PIPOptions?) {
        let context = Self.pipContext
        guard filter.style == .window else {
            AppState.shared.report(StreamError.notAWindow, context: context)
            return
        }
        var windowID = kCGNullWindowID
        var title = "Selected Window"
        // Which window was picked is only reported from macOS 15.2; before that the session cannot follow the
        // window's size and title, but it still shows it.
        if #available(macOS 15.2, *), let picked = filter.includedWindows.first {
            guard picked.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier else {
                AppState.shared.report(StreamError.ownWindow, context: context)
                return
            }
            windowID = picked.windowID
            title = WindowQuery.displayTitle(appName: picked.owningApplication?.applicationName, title: picked.title)
        }
        let snapshot = WindowQuery.snapshot(of: windowID)
        if let snapshot, snapshot.title != nil {
            // Same source as the title updates while the session runs.
            title = snapshot.displayTitle
        }
        let geometry = snapshot.map { WindowQuery.geometry(for: $0.bounds) }
            ?? .window(size: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        let window = WindowSource(windowID: windowID, title: title, pickedFilter: filter)
        launchWindowSession(id: UUID(), window: window, bounds: snapshot?.bounds ?? filter.contentRect,
                            geometry: geometry, options: options)
    }

    private func makeWindowPicker() -> WindowPickerCoordinator {
        if let windowPicker { return windowPicker }
        let picker = WindowPickerCoordinator()
        picker.onPick = { [weak self] filter, options in
            self?.launchPickedWindowSession(filter: filter, options: options)
        }
        picker.onFailure = { error in
            AppState.shared.report(EkranError(StreamError.message(for: error)), context: Self.pipContext)
        }
        windowPicker = picker
        return picker
    }

    private func register(_ session: StreamSession) {
        session.owner = self
        sessions[session.id] = session
        sessionOrder.append(session.id)
        session.start()
        publishSessions()
        updateHeartbeat()
        updateEscapeMonitor()
    }

    private func liveSessions() -> [StreamSession] {
        sessionOrder.compactMap { sessions[$0] }.filter(\.isLive)
    }

    private func removeSession(_ id: UUID, publish: Bool = true) {
        sessions[id] = nil
        sessionOrder.removeAll { $0 == id }
        if publish { publishSessions() }
        updateHeartbeat()
        updateEscapeMonitor()
    }

    /// Ends a session for a non-error reason and tells the user why (also on screen when `osdText` is set: the PIP
    /// disappeared without the user doing anything in Ekran, and the menu may be closed).
    private func end(_ session: StreamSession, notice: String, osdText: String? = nil) {
        session.stop()
        removeSession(session.id)
        Log.info(StreamLog.category, notice)
        AppState.shared.notify(notice)
        if let osdText {
            Services.osd?.showText(osdText, symbol: "pip.exit", on: DisplayGeometry.displayUnderMouse())
        }
    }

    private func publishSessions() {
        let infos = sessionOrder.compactMap { sessions[$0]?.info }
        AppState.shared.mutate { state in
            if state.streamSessions != infos { state.streamSessions = infos }
        }
    }

    private func configureEscapeMonitor() {
        escapeMonitor.onTrigger = { [weak self] in self?.stopFullScreenStreamsFromKeyboard() }
    }

    private func updateEscapeMonitor() {
        escapeMonitor.setEnabled(liveSessions().contains { !$0.isPIP })
    }

    private func stopFullScreenStreamsFromKeyboard() {
        let streams = liveSessions().filter { !$0.isPIP }
        guard !streams.isEmpty else { return }
        streams.forEach {
            $0.stop()
            removeSession($0.id, publish: false)
        }
        publishSessions()
        Log.info(StreamLog.category, "Full-screen streams stopped with the Escape key sequence")
        AppState.shared.notify("Display streaming stopped.")
    }

    // MARK: Heartbeat (measured FPS, window tracking, permission polling)

    private func updateHeartbeat() {
        let polling = permissionPollDeadline.map { $0 > Date() } ?? false
        let needed = !liveSessions().isEmpty || polling
        if needed, heartbeat == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.heartbeatTick() }
            timer.tolerance = 0.1
            // .common keeps it running during live resize and menu tracking.
            RunLoop.main.add(timer, forMode: .common)
            heartbeat = timer
            heartbeatTicks = 0
        } else if !needed, let timer = heartbeat {
            timer.invalidate()
            heartbeat = nil
        }
    }

    private func heartbeatTick() {
        heartbeatTicks += 1
        let now = CACurrentMediaTime()
        var changed = false
        for session in liveSessions() {
            if session.sampleFrameRate(now: now) { changed = true }
            // Window PIPs follow the window's size and title, and end when it closes.
            if session.isWindowSession, session.refreshWindowState() { changed = true }
        }
        let polling = permissionPollDeadline.map { $0 > Date() } ?? false
        if !polling { permissionPollDeadline = nil }
        // Every 3 s while sessions exist, every second while waiting for a requested permission.
        if polling || heartbeatTicks % 3 == 0 {
            refreshPermissionState()
        }
        if changed { publishSessions() }
        updateHeartbeat()
    }

    @discardableResult
    private func refreshPermissionState(known: Bool? = nil) -> Bool {
        let granted = known ?? CGPreflightScreenCaptureAccess()
        if granted { permissionPollDeadline = nil }
        if lastPermissionState != granted {
            if lastPermissionState != nil {
                Log.info(StreamLog.category, "Screen Recording permission is now \(granted ? "granted" : "not granted")")
            }
            lastPermissionState = granted
        }
        AppState.shared.mutate { state in
            if state.permissions.screenRecording != granted { state.permissions.screenRecording = granted }
        }
        return granted
    }

    private func openScreenRecordingSettings() {
        guard let url = URL(string: Self.screenRecordingSettingsURL) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Display changes

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        configureEscapeMonitor()
        AppEvents.shared.displaysChanged
            .sink { [weak self] change in self?.handleDisplaysChanged(change) }
            .store(in: &cancellables)
        AppEvents.shared.systemDidWake
            .sink { [weak self] _ in self?.handleWake() }
            .store(in: &cancellables)
        AppEvents.shared.screensDidWake
            .sink { [weak self] _ in self?.handleWake() }
            .store(in: &cancellables)
        // Also observed directly so changes are followed even without the display service.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.scheduleReconcile() }
            .store(in: &cancellables)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.handleWake() }
            .store(in: &cancellables)
        workspaceCenter.publisher(for: NSWorkspace.screensDidWakeNotification)
            .sink { [weak self] _ in self?.handleWake() }
            .store(in: &cancellables)
    }

    private func handleWake() {
        guard !liveSessions().isEmpty else { return }
        scheduleReconcile()
        wakeDebouncer.call { [weak self] in
            guard let self else { return }
            self.liveSessions().forEach { $0.refreshCaptureAfterWake() }
        }
    }

    private func handleDisplaysChanged(_ change: DisplayChange) {
        let removed = Set(change.removed.map(\.id))
        if !removed.isEmpty {
            // Window PIPs survive display changes: macOS moves the window and the capture follows it.
            for session in liveSessions() where !session.isWindowSession {
                if removed.contains(session.physicalSource) {
                    end(session, notice: Self.sourceDisconnectedNotice(session))
                } else if let target = session.target, removed.contains(target) {
                    end(session, notice: Self.targetDisconnectedNotice(session))
                }
                // A removed HiDPI helper or mirror master is left to the reconcile below: the session follows the
                // physical display to the display that shows it now, or ends when there is none.
            }
        }
        scheduleReconcile()
    }

    private func scheduleReconcile() {
        guard !sessions.isEmpty else { return }
        reconcileDebouncer.call { [weak self] in self?.reconcileDisplays() }
    }

    /// Lets sessions follow mode/arrangement/mirroring changes and stops those whose displays vanished.
    private func reconcileDisplays() {
        guard !DisplayQuery.activeDisplays().isEmpty else { return }
        var missing: [UUID] = []
        for session in liveSessions() {
            switch session.availability() {
            case .available:
                session.displayConfigurationDidChange()
            case .sourceIsTarget:
                end(session, notice: Self.sourceIsTargetNotice(session))
            case .sourceMissing, .targetMissing:
                missing.append(session.id)
            }
        }
        guard !missing.isEmpty else { return }
        // Displays briefly drop out during reconfiguration: confirm before ending sessions.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.confirmMissingDisplays(for: missing)
        }
    }

    private func confirmMissingDisplays(for ids: [UUID]) {
        for id in ids {
            guard let session = sessions[id], session.isLive else { continue }
            switch session.availability() {
            case .available:
                session.displayConfigurationDidChange()
            case .sourceIsTarget:
                end(session, notice: Self.sourceIsTargetNotice(session))
            case .sourceMissing:
                end(session, notice: Self.sourceDisconnectedNotice(session))
            case .targetMissing:
                end(session, notice: Self.targetDisconnectedNotice(session))
            }
        }
    }

    private static func sourceDisconnectedNotice(_ session: StreamSession) -> String {
        "\(session.context) stopped: “\(session.sourceName)” was disconnected."
    }

    private static func targetDisconnectedNotice(_ session: StreamSession) -> String {
        "Display streaming stopped: the target display “\(session.targetName ?? "display \(session.target ?? 0)")” was disconnected."
    }

    private static func sourceIsTargetNotice(_ session: StreamSession) -> String {
        "Display streaming stopped: “\(session.targetName ?? "The target display")” now shows the same picture as “\(session.sourceName)”."
    }
}

// MARK: - StreamSessionOwner

extension StreamService: StreamSessionOwner {
    func sessionDidChange(_ session: StreamSession) {
        publishSessions()
        updateHeartbeat()
    }

    func session(_ session: StreamSession, didFailWith error: Error, message: String) {
        AppState.shared.report(EkranError(message), context: session.context)
        publishSessions()
        updateHeartbeat()
        updateEscapeMonitor()
        if StreamError.code(of: error) == StreamError.Code.userDeclined {
            refreshPermissionState()
            openScreenRecordingSettings()
        }
        // Keep the failed entry visible for a moment so the UI can show the error, then drop it.
        let id = session.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.failedSessionLinger) { [weak self] in
            guard let self, let current = self.sessions[id], current.phase == .failed else { return }
            self.removeSession(id)
        }
    }

    func session(_ session: StreamSession, didEndWithNotice notice: String, osdText: String?) {
        end(session, notice: notice, osdText: osdText)
    }

    func sessionDidRequestClose(_ session: StreamSession) {
        stop(session.id)
    }

    func session(_ session: StreamSession, didRequest options: PIPOptions) {
        updateOptions(options, for: session.id)
    }
}

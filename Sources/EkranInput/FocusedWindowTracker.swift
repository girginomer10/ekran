import AppKit
import ApplicationServices
import Combine
import EkranCore

/// Remembers which display shows the focused window, for brightness keys set to "display with the focused window".
///
/// The event tap must not ask WindowServer itself (CGWindowListCopyWindowInfo is IPC, and NSWorkspace is main-thread
/// state), so the answer is computed here, on the main thread, and published to the tap through the routing snapshot.
/// It is looked up again whenever the focused window may have changed or moved:
///  • another app became active, the Space changed, a click ended (it may have focused another window of the same app
///    or finished dragging one to another display), the displays changed;
///  • the frontmost app reported through Accessibility that its focused or main window changed, or that one of its
///    windows moved or was resized. This covers keyboard-only changes no other event reveals: ⌘`, a Window menu item
///    chosen from the keyboard, a tiling or window-manager shortcut that moves the window to another display. Ekran's
///    own windows are watched through AppKit instead (Accessibility requests to itself would wait for this thread);
///  • the media key tap saw a shortcut (⌘, ⌃ or ⌥ + key) or left a brightness press to macOS (see KeyboardService);
///  • a brightness press Ekran performs looks synchronously at its key-down (`updateNow()`).
///
/// Main thread only.
final class FocusedWindowTracker {
    /// After an Accessibility (or own-window) notification: the app reports a change it has already made.
    static let notificationDelay: TimeInterval = 0.05
    /// After a shortcut seen by the tap: the app has not even received the key yet.
    static let shortcutDelay: TimeInterval = 0.15
    /// After a focus hint, one more look a moment later, in case the window server had not reordered the windows yet.
    private static let settleDelay: TimeInterval = 0.4

    /// Called when `display` changed.
    var onChange: (() -> Void)?
    /// The display containing the focused window's center (CoreGraphics ID — possibly a HiDPI helper or a mirror),
    /// nil when unknown or while inactive.
    private(set) var display: DisplayID?

    private var active = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mouseUpMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    /// The next look (every trigger) and the second look after a focus hint.
    private let nextLook = CoalescedLook(maximumPostponement: 0.5)
    private let settleLook = CoalescedLook(maximumPostponement: 1)
    /// Window notifications of the frontmost app (nil while Ekran itself is frontmost, or when the app reports none).
    private var appObserver: AppWindowObserver?
    /// NSWindow notifications of Ekran's own windows, while Ekran is the frontmost app.
    private var ownWindowObservers: [NSObjectProtocol] = []

    init() {
        nextLook.action = { [weak self] in self?.refresh() }
        settleLook.action = { [weak self] in self?.refresh() }
    }

    deinit {
        onChange = nil
        stop()
    }

    /// Starts / stops tracking. Idempotent.
    func setActive(_ newValue: Bool) {
        guard newValue != active else { return }
        active = newValue
        if newValue { start() } else { stop() }
    }

    /// Looks again after `delay` seconds (coalesced, see CoalescedLook). No-op while inactive.
    func setNeedsUpdate(after delay: TimeInterval) {
        guard active else { return }
        nextLook.schedule(after: delay)
    }

    /// The focused window may have changed or moved: looks again after `delay`, and once more a moment after the
    /// latest such hint. No-op while inactive.
    func focusMayHaveChanged(after delay: TimeInterval) {
        guard active else { return }
        nextLook.schedule(after: delay)
        settleLook.schedule(after: Self.settleDelay)
    }

    /// Looks now (synchronously, one CGWindowList query) and returns the focused window's display, nil when there is
    /// none. While active, the answer is also stored (`onChange` when it differs).
    @discardableResult
    func updateNow() -> DisplayID? {
        let current = DisplayGeometry.displayWithKeyWindow()
        if active, current != display {
            display = current
            onChange?()
        }
        return current
    }

    // MARK: - Lifecycle

    private func start() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                // The app's windows may still be ordering in: look now and once more a moment later.
                self.refresh()
                self.setNeedsUpdate(after: 0.3)
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self.watch(app ?? NSWorkspace.shared.frontmostApplication)
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let observer = self.appObserver,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier == observer.pid
                else { return }
                // Nothing left to unregister from.
                observer.invalidate(appTerminated: true)
                self.appObserver = nil
            },
            center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setNeedsUpdate(after: 0.5)
            },
        ]
        // Mouse events need no permission to observe (only key events do).
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            self?.setNeedsUpdate(after: 0.15)
        }
        AppEvents.shared.displaysChanged
            .sink { [weak self] _ in self?.setNeedsUpdate(after: 0.2) }
            .store(in: &cancellables)
        refresh()
        watch(NSWorkspace.shared.frontmostApplication)
    }

    private func stop() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
        if let mouseUpMonitor { NSEvent.removeMonitor(mouseUpMonitor) }
        mouseUpMonitor = nil
        cancellables.removeAll()
        nextLook.cancel()
        settleLook.cancel()
        watch(nil)
        if display != nil {
            display = nil
            onChange?()
        }
    }

    private func refresh() {
        guard active else { return }
        updateNow()
    }

    // MARK: - Window notifications of the frontmost app

    /// Follows the window notifications of `app`, the new frontmost app (nil: none).
    private func watch(_ app: NSRunningApplication?) {
        let target = app.flatMap { $0.isTerminated ? nil : $0 }
        let isOwnProcess = target?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        // Already following it (the app was activated again).
        if isOwnProcess, !ownWindowObservers.isEmpty { return }
        if let target, !isOwnProcess, appObserver?.pid == target.processIdentifier { return }
        appObserver?.invalidate(appTerminated: false)
        appObserver = nil
        stopObservingOwnWindows()
        guard let target else { return }
        if isOwnProcess {
            observeOwnWindows()
            return
        }
        let observer = AppWindowObserver(app: target) { [weak self] in
            self?.focusMayHaveChanged(after: Self.notificationDelay)
        }
        if observer.start() {
            appObserver = observer
        } else {
            Log.debug("input", "\(target.localizedName ?? "Process \(target.processIdentifier)") reports no window changes "
                + "through Accessibility; its focused window is tracked through activations, clicks and shortcuts only")
        }
    }

    /// Ekran itself is frontmost: follow its normal-level windows, the only ones that count as "the focused window"
    /// (DisplayGeometry.displayWithKeyWindow looks at layer 0; OSD and PIP panels float above it).
    private func observeOwnWindows() {
        let center = NotificationCenter.default
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didMoveNotification, NSWindow.didResizeNotification]
        ownWindowObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let window = note.object as? NSWindow, window.level == .normal else { return }
                self?.focusMayHaveChanged(after: Self.notificationDelay)
            }
        }
    }

    private func stopObservingOwnWindows() {
        ownWindowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        ownWindowObservers.removeAll()
    }
}

// MARK: - Accessibility observer

/// Accessibility notifications from one app about its windows: focused / main window changes, moves and resizes
/// (registered on the application element, they cover all of its windows). Delivered on the main run loop, in common
/// modes.
///
/// Registering and unregistering are requests the app's main thread must answer, so each carries a short timeout and
/// the first one that cannot complete (the app is busy, hung or still launching) ends the series: a hung app holds the
/// main thread up for one timeout at most. Main thread only.
private final class AppWindowObserver {
    private static let notifications: [String] = [
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXWindowMovedNotification, kAXWindowResizedNotification,
    ]
    /// Per request while registering.
    private static let registrationTimeout: Float = 0.25
    /// Per request while unregistering: nothing depends on the answer.
    private static let removalTimeout: Float = 0.05

    let pid: pid_t
    private let element: AXUIElement
    private let onNotification: () -> Void
    private var observer: AXObserver?
    private var registered: [String] = []

    init(app: NSRunningApplication, onNotification: @escaping () -> Void) {
        pid = app.processIdentifier
        element = AXUIElementCreateApplication(pid)
        self.onNotification = onNotification
    }

    deinit {
        invalidate(appTerminated: false)
    }

    /// Registers for the notifications. False when the app accepted none of them (nothing is left registered).
    func start() -> Bool {
        guard observer == nil else { return true }
        var created: AXObserver?
        guard AXObserverCreate(pid, appWindowObserverCallback, &created) == .success, let created else { return false }
        AXUIElementSetMessagingTimeout(element, Self.registrationTimeout)
        // Unretained: the run loop source is removed (on this thread, in invalidate) before this object goes away,
        // and callbacks only ever arrive through that source.
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.notifications {
            let result = AXObserverAddNotification(created, element, name as CFString, refcon)
            if result == .success {
                registered.append(name)
            } else if result == .cannotComplete {
                break
            }
        }
        guard !registered.isEmpty else { return false }
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        return true
    }

    /// Stops the notifications and releases the observer. `appTerminated`: the app is gone, nothing to unregister.
    func invalidate(appTerminated: Bool) {
        guard let observer else { return }
        self.observer = nil
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        if !appTerminated {
            AXUIElementSetMessagingTimeout(element, Self.removalTimeout)
            for name in registered {
                // Not answering: skip the rest; they end with the observer's port.
                if AXObserverRemoveNotification(observer, element, name as CFString) == .cannotComplete { break }
            }
        }
        registered.removeAll()
    }

    fileprivate func received() {
        onNotification()
    }
}

/// AXObserver callback (main run loop); `refcon` is an unretained AppWindowObserver.
private func appWindowObserverCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString,
                                       _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<AppWindowObserver>.fromOpaque(refcon).takeUnretainedValue().received()
}

// MARK: - Coalesced look

/// One pending call on the main run loop, in common modes (it also runs while a menu or a modal panel is open, and
/// never waits for the main dispatch queue). A new request moves it to the new deadline — the latest request wins —
/// but never past `maximumPostponement` after the first request it absorbed, so a stream of requests (a window that
/// keeps moving, shortcuts typed in a row) cannot starve it. Main thread only.
private final class CoalescedLook {
    var action: (() -> Void)?
    private let maximumPostponement: TimeInterval
    private var timer: Timer?
    /// systemUptime of the first request the pending call absorbed.
    private var firstRequest: TimeInterval?

    init(maximumPostponement: TimeInterval) {
        self.maximumPostponement = maximumPostponement
    }

    deinit {
        timer?.invalidate()
    }

    func schedule(after delay: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        let first = firstRequest ?? now
        let due = min(now + max(0, delay), first + maximumPostponement)
        timer?.invalidate()
        firstRequest = first
        timer = MainRunLoop.schedule(after: max(0, due - now), inModes: [.common]) { [weak self] in
            guard let self else { return }
            self.timer = nil
            self.firstRequest = nil
            self.action?()
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        firstRequest = nil
    }
}

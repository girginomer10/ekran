import AppKit
import ApplicationServices
import Combine
import EkranCore

/// Keyboard integration:
///  • brightness / volume media keys through a CGEvent tap (needs Accessibility access) — routed to
///    BrightnessServicing (DDC, software dimming, XDR) with an OSD, or passed through to macOS;
///  • global shortcuts through Carbon hotkeys (no permission needed) — executed by AutomationServicing;
///  • Accessibility permission tracking, published in AppState.permissions.accessibility.
///
/// Threading: the service's state is confined to the main thread — except the media key tap. The tap runs on a
/// dedicated thread (EventTap), so typing in other apps never waits for Ekran's main thread. A MediaKeyRouter decides
/// there from an immutable MediaKeyRouting snapshot that this service rebuilds on the main thread whenever one of its
/// inputs changes (settings, AppState displays / controls / HiDPI mirrors / blackouts, the audio output, the focused
/// window), and the brightness / volume work it decides on comes back to the main thread asynchronously.
public final class KeyboardService: KeyboardServicing {
    public init() {}

    // MARK: - KeyboardServicing

    public var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    public var isRecordingShortcut: Bool = false {
        didSet {
            guard oldValue != isRecordingShortcut else { return }
            let recording = isRecordingShortcut
            MainThread.run { [weak self] in
                guard let self, self.isStarted else { return }
                self.hotkeys.setSuspended(recording)
            }
        }
    }

    public func start() {
        MainThread.run { [weak self] in self?.startOnMain() }
    }

    public func stop() {
        MainThread.sync { self.stopOnMain() }
    }

    public func requestAccessibility() {
        MainThread.run { [weak self] in self?.requestAccessibilityOnMain() }
    }

    public func reloadHotkeys() {
        MainThread.run { [weak self] in
            guard let self, self.isStarted else { return }
            let bindings = SettingsStore.shared.settings.hotkeys
            self.appliedHotkeys = bindings
            self.hotkeys.update(bindings: bindings)
        }
    }

    // MARK: - State (main thread only)

    private(set) var isStarted = false
    private var cancellables = Set<AnyCancellable>()
    /// SettingsStore.settings.keyboard as last applied to the tap / audio monitor / focus tracking policy.
    private(set) var keyboardSettings = KeyboardSettings()
    private var appliedHotkeys: [HotkeyBinding] = []
    /// The media key tap. Its handler (a MediaKeyRouter) runs on the tap's own thread.
    let tap = EventTap(mask: MediaKeyDecoder.eventMask, threadName: "app.ekran.input.media-keys")
    /// The snapshot the tap decides from: replaced here on the main thread, read on the tap thread.
    let routing = MediaKeyRoutingStore()
    let hotkeys = HotkeyCenter()
    let audioOutput = AudioOutputMonitor()
    let focusTracker = FocusedWindowTracker()
    /// A routing snapshot rebuild is queued on the main run loop.
    var routingUpdateScheduled = false
    /// Native displays to re-read shortly (see refreshNativeLevelsSoon(_:)).
    var pendingNativeRefresh = Set<DisplayID>()
    var nativeRefreshScheduled = false
    /// Brightness keys following the focused window: what the tap chose for the current press (`decided`, also
    /// carried by its auto-repeats) and the targets the main thread chose instead at its key-down
    /// (see focusedWindowTargets(decided:isRepeat:)).
    var focusedPress: (decided: [DisplayID], targets: [DisplayID])?

    private var trustTimer: DispatchSourceTimer?
    private var trustPollInterval: TimeInterval = 0
    private var lastTrusted: Bool?
    private var tapFailureReported = false
    private var tapRetryScheduled = false
    private var accessibilityObserver: DistributedNotificationObserver?
    private var didShowSystemPrompt = false

    private static let fastPollInterval: TimeInterval = 2
    private static let slowPollInterval: TimeInterval = 30
    /// Retry delay after the tap thread did not answer in time.
    private static let tapRetryDelay: TimeInterval = 1
    private static let promptedDefaultsKey = "app.ekran.input.didPromptForAccessibility"
    /// Posted by the system whenever any app's Accessibility permission changes.
    private static let accessibilityChangedNotification = "com.apple.accessibility.api"

    // MARK: - Lifecycle

    private func startOnMain() {
        guard !isStarted else { return }
        isStarted = true

        let settings = SettingsStore.shared.settings
        keyboardSettings = settings.keyboard
        appliedHotkeys = settings.hotkeys

        hotkeys.onAction = { action in
            guard let automation = Services.automation else {
                Log.warning("input", "Shortcut for \"\(action.label)\" ignored: the automation service is not available")
                return
            }
            automation.perform(action)
        }
        hotkeys.setSuspended(isRecordingShortcut)
        hotkeys.update(bindings: settings.hotkeys)

        audioOutput.onChange = { [weak self] in self?.scheduleRoutingUpdate() }
        focusTracker.onChange = { [weak self] in self?.scheduleRoutingUpdate() }
        audioOutput.setActive(keyboardSettings.mediaKeysEnabled && keyboardSettings.volumeKeysControlDisplays)

        accessibilityObserver = DistributedNotificationObserver(name: Self.accessibilityChangedNotification) { [weak self] in
            // TCC applies the change asynchronously; look again a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.checkTrust() }
        }

        observeSettings()
        observeRoutingInputs()
        updateRouting()
        checkTrust()
        promptForAccessibilityOnFirstLaunchIfNeeded()

        Log.info("input", "Keyboard service started (media keys \(keyboardSettings.mediaKeysEnabled ? "on" : "off"), "
            + "Accessibility \(lastTrusted == true ? "granted" : "not granted"), \(hotkeys.registeredCount) shortcut(s))")
    }

    private func stopOnMain() {
        guard isStarted else { return }
        isStarted = false
        cancellables.removeAll()
        trustTimer?.cancel()
        trustTimer = nil
        trustPollInterval = 0
        accessibilityObserver = nil
        removeTap(reason: "service stopped")
        tap.shutdown()
        hotkeys.shutdown()
        hotkeys.onAction = nil
        audioOutput.setActive(false)
        audioOutput.onChange = nil
        focusTracker.setActive(false)
        focusTracker.onChange = nil
        routing.update(.inactive)
        pendingNativeRefresh.removeAll()
        focusedPress = nil
        lastTrusted = nil
        Log.info("input", "Keyboard service stopped")
    }

    private func observeSettings() {
        // didChange is emitted after the store holds the new value (the routing rebuild re-reads the store). Delivered
        // on the next main loop iteration, so tap changes never run inside the code that changed a setting.
        SettingsStore.shared.didChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] settings in self?.settingsChanged(settings) }
            .store(in: &cancellables)
    }

    /// AppState inputs of the routing snapshot. @Published emits in willSet, so the rebuild is deferred until the new
    /// values are stored — which also coalesces changes that arrive together.
    private func observeRoutingInputs() {
        let state = AppState.shared
        Publishers.MergeMany(
            state.$displays.map { _ in () }.eraseToAnyPublisher(),
            state.$controls.map { _ in () }.eraseToAnyPublisher(),
            state.$hiDPIMirrors.map { _ in () }.eraseToAnyPublisher(),
            state.$blackedOut.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in MainThread.run { self?.scheduleRoutingUpdate() } }
        .store(in: &cancellables)
    }

    private func settingsChanged(_ settings: AppSettings) {
        guard isStarted else { return }
        // Keyboard settings, xdrInUnifiedRange, display aliases and xdrAllowed all feed the routing snapshot.
        updateRouting()
        if settings.keyboard != keyboardSettings {
            apply(keyboard: settings.keyboard)
        }
        if settings.hotkeys != appliedHotkeys {
            appliedHotkeys = settings.hotkeys
            hotkeys.update(bindings: settings.hotkeys)
        }
    }

    private func apply(keyboard: KeyboardSettings) {
        let previous = keyboardSettings
        keyboardSettings = keyboard
        if previous.mediaKeysEnabled != keyboard.mediaKeysEnabled {
            Log.info("input", "Media keys \(keyboard.mediaKeysEnabled ? "enabled" : "disabled")")
        }
        audioOutput.setActive(keyboard.mediaKeysEnabled && keyboard.volumeKeysControlDisplays)
        updateTapState()
    }

    // MARK: - Accessibility

    /// Polls AXIsProcessTrusted (every 2 s until granted, then every 30 s), publishes it, and installs or
    /// removes the event tap accordingly.
    private func checkTrust() {
        guard isStarted else { return }
        let trusted = AXIsProcessTrusted()
        let previous = lastTrusted
        if trusted != previous {
            lastTrusted = trusted
            AppState.shared.mutate { state in
                if state.permissions.accessibility != trusted { state.permissions.accessibility = trusted }
            }
            if previous != nil {
                Log.info("input", trusted ? "Accessibility access granted" : "Accessibility access revoked")
                // A tap created under the previous permission state stops receiving events — rebuild it.
                removeTap(reason: "Accessibility permission changed")
            }
        }
        updateTapState()
        if trusted {
            // Runs on the tap thread; logs there if the system had disabled the tap.
            tap.reenableIfNeeded()
        }
        schedulePolling(every: trusted ? Self.slowPollInterval : Self.fastPollInterval)
    }

    private func schedulePolling(every interval: TimeInterval) {
        guard isStarted else { return }
        if trustTimer != nil, trustPollInterval == interval { return }
        trustTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
        timer.setEventHandler { [weak self] in self?.checkTrust() }
        timer.resume()
        trustTimer = timer
        trustPollInterval = interval
    }

    private func requestAccessibilityOnMain() {
        if AXIsProcessTrusted() {
            checkTrust()
            return
        }
        if didShowSystemPrompt {
            // macOS tends to suppress repeated prompts; after the first one go straight to the settings pane.
            openAccessibilitySettings()
        } else {
            didShowSystemPrompt = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            Log.info("input", "Requested Accessibility access")
        }
        schedulePolling(every: Self.fastPollInterval)
    }

    private func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) {
                Log.info("input", "Opened Accessibility settings")
                return
            }
        }
        AppState.shared.report(EkranError("Open System Settings › Privacy & Security › Accessibility and enable Ekran."),
                               context: "Accessibility access")
    }

    /// Media keys are on by default and need Accessibility access: ask once, on the very first launch.
    private func promptForAccessibilityOnFirstLaunchIfNeeded() {
        guard keyboardSettings.mediaKeysEnabled, lastTrusted == false else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.promptedDefaultsKey) else { return }
        defaults.set(true, forKey: Self.promptedDefaultsKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isStarted, !AXIsProcessTrusted() else { return }
            self.requestAccessibilityOnMain()
        }
    }

    // MARK: - Event tap

    /// Installs the tap iff media keys are enabled and Accessibility access is granted; removes it otherwise.
    private func updateTapState() {
        guard isStarted else { return }
        let wanted = keyboardSettings.mediaKeysEnabled && lastTrusted == true
        if wanted, !tap.isInstalled {
            installTap()
        } else if !wanted, tap.isInstalled {
            removeTap(reason: keyboardSettings.mediaKeysEnabled ? "Accessibility access missing" : "media keys disabled")
        }
        updateFocusTracking()
    }

    private func installTap() {
        // The tap decides from the snapshot from its very first event.
        updateRouting()
        let router = makeRouter()
        switch tap.install(handler: router.handle(type:event:)) {
        case .installed:
            tapFailureReported = false
            Log.info("input", "Media key tap installed")
        case .refused:
            // Typically a stale permission entry (e.g. after an update changed the code signature).
            guard !tapFailureReported else { return }
            tapFailureReported = true
            Log.error("input", "Could not create the media key event tap although Accessibility access is granted; retrying periodically")
            AppState.shared.report(
                EkranError("Brightness and volume keys can't be intercepted. Remove Ekran from System Settings › Privacy & Security › Accessibility, then add it again."),
                context: "Media keys")
        case .timedOut:
            Log.warning("input", "The media key tap thread did not answer in time; retrying shortly")
            scheduleTapRetry()
        }
    }

    private func scheduleTapRetry() {
        guard !tapRetryScheduled else { return }
        tapRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tapRetryDelay) { [weak self] in
            guard let self else { return }
            self.tapRetryScheduled = false
            self.updateTapState()
        }
    }

    private func removeTap(reason: String) {
        guard tap.isInstalled else { return }
        // The tap's router (and its press state) goes with it.
        tap.uninstall()
        Log.info("input", "Media key tap removed (\(reason))")
        updateFocusTracking()
    }

    /// The focused-window display is only worth computing while the tap exists and targets it.
    private func updateFocusTracking() {
        focusTracker.setActive(isStarted && tap.isInstalled
            && keyboardSettings.brightnessKeysTarget == .displayWithFocusedWindow)
    }
}

/// Observes a distributed notification with immediate delivery (accessory apps are usually inactive, and
/// inactive apps otherwise get distributed notifications only on activation).
final class DistributedNotificationObserver: NSObject {
    private let action: () -> Void

    init(name: String, action: @escaping () -> Void) {
        self.action = action
        super.init()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(received(_:)),
                                                            name: Notification.Name(name), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func received(_ notification: Notification) {
        MainThread.run(action)
    }
}

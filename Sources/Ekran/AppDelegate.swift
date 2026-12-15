import AppKit
import Combine
import CryptoKit
import EkranCore
import EkranDisplays
import EkranDDC
import EkranVirtual
import EkranColor
import EkranBrightness
import EkranStream
import EkranInput
import EkranAutomation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private let router = UIRouter()
    private let commandBridge = CommandBridgeServer()
    private var instanceLock: InstanceLock?
    private var cancellables = Set<AnyCancellable>()
    /// This process found another Ekran running, asked it to show its menu and is quitting without touching state.
    private var handedOff = false
    private var servicesStarted = false
    /// ekran:// links that arrived before the services were running.
    private var pendingURLs: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        // URL scheme (ekran://…): the handler is installed early so links that launch the app are not lost.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 0. Exactly one instance per user (exclusive lock, released by the kernel on exit or crash).
        switch InstanceLock.acquire() {
        case .acquired(let lock):
            instanceLock = lock
        case .heldByAnotherInstance:
            handOffToRunningInstance()
            return
        }
        Log.info("app", "Ekran \(EkranApp.version) (\(EkranApp.build)) launching")

        // 1. Register services (inits are side-effect free).
        Services.display = DisplayService()
        Services.ddc = DDCService()
        Services.virtualScreens = VirtualScreenService()
        Services.color = ColorService()
        Services.brightness = BrightnessService()
        Services.stream = StreamService()
        Services.osd = OSDService()
        Services.keyboard = KeyboardService()
        Services.automation = AutomationService()
        Services.ui = router

        // 2. UI shell.
        let status = StatusItemController()
        statusItemController = status
        router.statusItem = status

        // 3. Start services (display first, automation last).
        Services.startAll()
        servicesStarted = true

        // 4. Command-line bridge (sealed distributed notifications, see CommandBridgeServer).
        commandBridge.start()

        // 5. Links that arrived while starting.
        let queued = pendingURLs
        pendingURLs.removeAll()
        queued.forEach(handleIncoming(_:))

        // 6. Surface errors when the popover is closed.
        AppState.shared.$toast
            .compactMap { $0 }
            .filter { $0.isError }
            .sink { [weak self] toast in
                guard let self, self.statusItemController?.isMenuShown != true else { return }
                Services.osd?.showText(toast.text, symbol: "exclamationmark.triangle.fill", on: DisplayGeometry.displayUnderMouse())
            }
            .store(in: &cancellables)

        // 7. Developer snapshot mode (EKRAN_SNAPSHOT_DIR); no-op otherwise.
        UISnapshotter.runIfRequested()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A hand-off duplicate never loaded settings or started services: it must not write settings.json either.
        guard !handedOff, servicesStarted else { return }
        Log.info("app", "Ekran terminating")
        commandBridge.stop()
        Services.stopAll()
        SettingsStore.shared.saveNow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard servicesStarted else { return false }
        router.openSettings(tab: nil, display: nil)
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(handleIncoming(_:))
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: string) else { return }
        handleIncoming(url)
    }

    private func handleIncoming(_ url: URL) {
        guard !handedOff else {
            // Links are never forwarded over the command bridge: that would skip the link confirmation.
            Log.info("app", "Ignoring a \(url.scheme ?? "") link received by a duplicate Ekran instance")
            return
        }
        guard servicesStarted, let automation = Services.automation else {
            pendingURLs.append(url)
            return
        }
        automation.handle(url: url)
    }

    /// Another Ekran owns the instance lock: ask it to show its menu, then quit without touching any state.
    ///
    /// The running instance may itself still be starting: it replaces its command-line key before attaching its
    /// notification observer, so a request sealed with an old key—or posted during the narrow window between key
    /// rotation and observer registration—can be dropped. This therefore re-seals whenever the key file changes,
    /// re-posts the same sealed request (same request id, deduplicated by RequestLedger) every ~0.4 s, nudges the
    /// running instance once if the key is still missing after ~0.3 s, and terminates immediately once answered (or
    /// after two seconds).
    private func handOffToRunningInstance() {
        handedOff = true
        Log.info("app", "Another Ekran instance is running; showing its menu and quitting")
        let center = DistributedNotificationCenter.default()
        let request = CommandRequest(verb: "menu")
        let started = Date()
        var sentWith: Data?
        var currentKey: SymmetricKey?
        var sealed: String?
        var lastPost = Date.distantPast
        var keyCheckSent = false
        var finished = false
        var responses: NSObjectProtocol?
        var timer: Timer?

        func finish() {
            guard !finished else { return }
            finished = true
            timer?.invalidate()
            timer = nil
            if let responses { center.removeObserver(responses) }
            responses = nil
            MainRunLoop.perform(inModes: [.common]) { NSApp.terminate(nil) }
        }

        func postIfNeeded() {
            guard !finished else { return }
            let now = Date()
            guard let key = CommandBridge.loadKey() else {
                if !keyCheckSent, now.timeIntervalSince(started) >= 0.3 {
                    keyCheckSent = true
                    center.postNotificationName(CommandBridge.keyCheckNotification, object: nil, userInfo: nil,
                                                deliverImmediately: true)
                }
                return
            }
            let raw = key.withUnsafeBytes { Data($0) }
            if raw != sentWith || sealed == nil {
                guard let fresh = CommandBridge.sealRequest(request, key: key) else { return }
                currentKey = key
                sentWith = raw
                sealed = fresh
                lastPost = now
                center.postNotificationName(CommandBridge.requestNotification, object: fresh, userInfo: nil,
                                            deliverImmediately: true)
            } else if let payload = sealed, now.timeIntervalSince(lastPost) >= 0.4 {
                lastPost = now
                center.postNotificationName(CommandBridge.requestNotification, object: payload, userInfo: nil,
                                            deliverImmediately: true)
            }
        }

        responses = center.addObserver(forName: CommandBridge.responseNotification, object: nil, queue: .main) { note in
            guard !finished, let payload = note.object as? String else { return }
            let matched = currentKey.flatMap { CommandBridge.openResponse(payload, key: $0) }?.id == request.id
                || CommandBridge.loadKey().flatMap { CommandBridge.openResponse(payload, key: $0) }?.id == request.id
            if matched { finish() }
        }

        postIfNeeded()
        guard !finished else { return }
        let poll = Timer(timeInterval: 0.1, repeats: true) { _ in
            if !finished && Date().timeIntervalSince(started) < 2 {
                postIfNeeded()
                return
            }
            finish()
        }
        timer = poll
        RunLoop.main.add(poll, forMode: .common)
    }
}

/// Implements UIRouting for the services and UI modules.
final class UIRouter: UIRouting {
    weak var statusItem: StatusItemController?
    private lazy var settingsWindow = SettingsWindowController()

    func openSettings(tab: SettingsTab?, display: DisplayKey?) {
        MainThread.run {
            if let tab { AppState.shared.settingsTab = tab }
            if let display {
                AppState.shared.settingsDisplay = display
                if tab == nil { AppState.shared.settingsTab = .displays }
            }
            self.statusItem?.closeMenu()
            self.settingsWindow.show()
        }
    }

    func showMenu() { MainThread.run { self.statusItem?.showMenu() } }
    func closeMenu() { MainThread.run { self.statusItem?.closeMenu() } }
    func quit() { MainThread.run { NSApp.terminate(nil) } }
}

import Foundation
import Combine
import EkranCore
import EkranPrivate

/// Presets, configuration protection, automation rules, hotkey actions, the CLI / URL command language,
/// launch at login, system display overrides and the command line tool.
///
/// Internally everything runs on the main thread (public entry points hop there when needed); display
/// changes are made through the other services and never block the main thread with waits — multi-step
/// work (presets, rules, protection) runs as step chains with settle delays.
public final class AutomationService: AutomationServicing {
    private let protection: ConfigurationProtection
    private let presets: PresetEngine
    private let actions: DisplayActions
    private let rules: RuleEngine
    private let commands: CommandExecutor
    private let links = LinkConfirmation()
    private let loginItem = LoginItemController()
    private var cancellables = Set<AnyCancellable>()
    private var lastProtectionSettings = ProtectionSettings()
    private var running = false

    public init() {
        // Object graph only — other services are not touched before start().
        let protection = ConfigurationProtection()
        let presets = PresetEngine(protection: protection)
        let actions = DisplayActions(presets: presets, protection: protection)
        self.protection = protection
        self.presets = presets
        self.actions = actions
        self.rules = RuleEngine(presets: presets, protection: protection, actions: actions)
        self.commands = CommandExecutor(presets: presets, actions: actions, protection: protection)
    }

    // MARK: - Lifecycle

    public func start() {
        MainThread.run { self.startOnMain() }
    }

    private func startOnMain() {
        guard !running else { return }
        running = true
        let settings = SettingsStore.shared.settings
        Log.info(automationLog, "Starting: \(settings.presets.count) preset(s), \(settings.rules.filter(\.enabled).count) active rule(s), protection \(settings.protection.enabled ? "on" : "off")")

        protection.start()
        rules.start()
        loginItem.start()

        let events = AppEvents.shared
        events.displaysChanged
            .sink { [weak self] change in MainThread.run { self?.displaysChanged(change) } }
            .store(in: &cancellables)
        events.systemDidWake
            .sink { [weak self] in MainThread.run { self?.systemDidWake() } }
            .store(in: &cancellables)
        events.userChangedConfiguration
            .sink { [weak self] change in
                MainThread.run {
                    guard let self, self.running else { return }
                    self.protection.userChangedConfiguration(change)
                }
            }
            .store(in: &cancellables)
        AppState.shared.$pendingModeChanges
            .map(\.isEmpty)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] isEmpty in
                MainThread.run {
                    guard let self, self.running else { return }
                    self.protection.pendingModeChangesChanged(isEmpty: isEmpty)
                }
            }
            .store(in: &cancellables)
        AppState.shared.$unconfirmedModeKeys
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] keys in
                MainThread.run {
                    guard let self, self.running else { return }
                    self.protection.unconfirmedModeKeysChanged(keys)
                }
            }
            .store(in: &cancellables)

        lastProtectionSettings = settings.protection
        // didChange (not $settings, which emits in willSet): protection reads the store when it reacts.
        SettingsStore.shared.didChange
            .map(\.protection)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] new in
                guard let self, self.running else { return }
                let old = self.lastProtectionSettings
                self.lastProtectionSettings = new
                self.protection.settingsChanged(from: old, to: new)
            }
            .store(in: &cancellables)
    }

    public func stop() {
        MainThread.sync {
            guard running else { return }
            running = false
            cancellables.removeAll()
            rules.stop()
            presets.stop()
            actions.stop()
            protection.stop()
            loginItem.stop()
            Log.info(automationLog, "Stopped")
        }
    }

    private func displaysChanged(_ change: DisplayChange) {
        guard running else { return }
        // Drop any queued pre-event layout/property capture before rules can beginSuppression() and promote it
        // (HiDPI helper-only additions and removals do not count as a topology change).
        if !change.isEmpty { protection.cancelQueuedCaptureForSystemEvent(for: change) }
        // Rules first: a starting rule suspends protection until it has finished.
        rules.displaysChanged(change)
        protection.displaysChanged(change)
    }

    private func systemDidWake() {
        guard running else { return }
        Log.debug(automationLog, "System woke")
        protection.cancelQueuedCaptureForSystemEvent()
        rules.systemDidWake()
        protection.systemDidWake()
    }

    // MARK: - Presets

    @discardableResult
    public func saveCurrentConfiguration(name: String) -> ConfigurationPreset {
        MainThread.sync {
            guard Displays.servicesReady else {
                // Should not happen after start(); keep an empty preset rather than crashing.
                let preset = ConfigurationPreset(name: name.trimmed.isEmpty ? "Preset" : name.trimmed)
                SettingsStore.shared.update { $0.presets.append(preset) }
                return preset
            }
            return presets.save(named: name)
        }
    }

    public func applyPreset(_ presetID: UUID) {
        presets.apply(presetID)
    }

    public func deletePreset(_ presetID: UUID) {
        MainThread.run { self.presets.delete(presetID) }
    }

    // MARK: - Hotkey actions

    public func perform(_ action: HotkeyAction) {
        actions.perform(action)
    }

    // MARK: - Commands & URL scheme

    public func execute(_ request: CommandRequest, completion: @escaping (CommandResponse) -> Void) {
        commands.execute(request, completion: completion)
    }

    public func handle(url: URL) {
        MainThread.run { self.handleOnMain(url) }
    }

    /// ekran:// links come from anywhere (web pages, any app): read-only and UI verbs run directly, everything else
    /// only after the user allowed it in a prompt (see LinkConfirmation).
    private func handleOnMain(_ url: URL) {
        guard url.scheme?.lowercased() == CommandBridge.urlScheme, let request = CommandRequest.parse(url: url) else {
            AppState.shared.report(EkranError("“\(url.absoluteString)” is not a valid Ekran link."), context: "URL scheme")
            return
        }
        Log.info(automationLog, "URL: \(url.absoluteString)")
        switch request.verb {
        case "menu":
            Services.ui?.showMenu()
        case "settings":
            let tab = request.options["tab"].flatMap { CommandValues.settingsTab($0) }
            var display: DisplayKey?
            if let selector = request.options["display"], Displays.servicesReady {
                switch try? DisplaySelector.match(selector, allowAll: false) {
                case .online(let list)?: display = list.first?.key
                case .disconnected(let d)?: display = d.key
                case nil: break
                }
            }
            Services.ui?.openSettings(tab: tab, display: display)
        default:
            // A malformed link is reported right away instead of asking about something that can't run.
            if let problem = commands.problem(with: request) {
                AppState.shared.report(EkranError(problem), context: "ekran://\(request.verb)")
                return
            }
            guard LinkConfirmation.needsConfirmation(request) else {
                runLink(request) {}
                return
            }
            // Resolved now, while the link is fresh: the prompt names exactly what will change, and exactly that runs
            // after Allow (a display picked with "mouse" stays the one under the pointer when the link was opened).
            let pinned: PinnedLink
            do {
                pinned = try commands.pinnedLink(request)
            } catch {
                AppState.shared.report(error, context: "ekran://\(request.verb)")
                return
            }
            links.confirm(pinned, url: url.absoluteString) { [weak self] allowed, done in
                guard let self else { return done() }
                self.runLink(allowed, done: done)
            }
        }
    }

    /// Runs a link's command; a failure is shown in the app (nobody reads a link's output). `done` is called once the
    /// command has answered.
    private func runLink(_ request: CommandRequest, done: @escaping () -> Void) {
        commands.execute(request) { response in
            if !response.ok {
                AppState.shared.report(EkranError(response.error ?? "The command failed."), context: "ekran://\(request.verb)")
            }
            done()
        }
    }

    // MARK: - Launch at login

    /// True when Ekran is registered as a login item, including while macOS waits for the user's approval in
    /// System Settings › General › Login Items (the same value is mirrored into settings.general.launchAtLogin).
    public var launchAtLoginEnabled: Bool { loginItem.isEnabled }

    public func setLaunchAtLogin(_ enabled: Bool) throws {
        try MainThread.syncThrowing { try loginItem.set(enabled) }
    }

    // MARK: - Display overrides (administrator prompt off the main thread; completions on main)

    public func overrideStatus(for id: DisplayID) -> OverrideStatus {
        MainThread.sync { DisplayOverrides.status(for: id) }
    }

    public func installOverride(for id: DisplayID, options: OverrideOptions, completion: @escaping (Error?) -> Void) {
        MainThread.run { DisplayOverrides.install(for: id, options: options, completion: completion) }
    }

    public func removeOverride(for id: DisplayID, completion: @escaping (Error?) -> Void) {
        MainThread.run { DisplayOverrides.remove(for: id, completion: completion) }
    }

    // MARK: - Command line tool

    public func installCommandLineTool(completion: @escaping (Error?) -> Void) {
        MainThread.run { CommandLineTool.install(completion: completion) }
    }

    public var commandLineToolInstalled: Bool { CommandLineTool.isInstalled }
}

extension MainThread {
    /// Throwing variant of `sync` (runs inline on the main thread, otherwise waits for it).
    static func syncThrowing<T>(_ block: () throws -> T) throws -> T {
        if Thread.isMainThread { return try block() }
        return try DispatchQueue.main.sync(execute: block)
    }
}

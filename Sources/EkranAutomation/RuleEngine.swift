import Foundation
import EkranCore

/// Automation rules (SettingsStore.settings.rules): trigger detection and sequential action execution.
/// All methods run on the main thread.
final class RuleEngine {
    private unowned let presets: PresetEngine
    private unowned let protection: ConfigurationProtection
    private unowned let actions: DisplayActions
    private let registry = SequenceRegistry()
    private let launchTimer = MainTimer()
    /// Loop guard: a rule runs at most 3 times per minute.
    private var limiter = RateLimiter<UUID>(limit: 3, window: 60)
    private var lastPhysicalCount: Int?
    private var running = false

    init(presets: PresetEngine, protection: ConfigurationProtection, actions: DisplayActions) {
        self.presets = presets
        self.protection = protection
        self.actions = actions
    }

    private var enabledRules: [AutomationRule] { SettingsStore.shared.settings.rules.filter(\.enabled) }

    // MARK: Lifecycle

    func start() {
        running = true
        let displays = AppState.shared.displays
        lastPhysicalCount = displays.isEmpty ? nil : Displays.physicalCount(displays)
        launchTimer.schedule(after: 2) { [weak self] in
            self?.fire(reason: "Ekran launched") { $0 == .appLaunched }
        }
    }

    func stop() {
        running = false
        launchTimer.cancel()
        registry.cancelAll()
    }

    // MARK: Triggers

    /// Evaluates display connect/disconnect/count triggers. Returns true if at least one rule was started.
    /// Called BEFORE protection sees the same change, so protection defers to a starting rule.
    @discardableResult
    func displaysChanged(_ change: DisplayChange) -> Bool {
        guard running else { return false }
        let newCount = Displays.physicalCount(change.current)
        let countChanged = lastPhysicalCount.map { $0 != newCount } ?? false
        lastPhysicalCount = newCount

        func matches(_ info: DisplayInfo, _ key: DisplayKey?) -> Bool {
            if let key { return info.key == key }
            // "Any display" means real displays: never virtual screens or HiDPI helpers.
            return info.kind != .virtual
        }

        var started = false
        for rule in enabledRules {
            switch rule.trigger {
            case .displayConnected(let key):
                if let info = change.added.first(where: { matches($0, key) }) {
                    started = run(rule, reason: "\(Displays.name(info)) connected") || started
                }
            case .displayDisconnected(let key):
                if let info = change.removed.first(where: { matches($0, key) }) {
                    started = run(rule, reason: "\(info.name) disconnected") || started
                }
            case .displayCountIs(let count):
                if countChanged && newCount == count {
                    started = run(rule, reason: "display count is \(count)") || started
                }
            case .appLaunched, .systemWoke:
                break
            }
        }
        return started
    }

    @discardableResult
    func systemDidWake() -> Bool {
        fire(reason: "Mac woke from sleep") { $0 == .systemWoke }
    }

    @discardableResult
    private func fire(reason: String, where predicate: (RuleTrigger) -> Bool) -> Bool {
        guard running else { return false }
        var started = false
        for rule in enabledRules where predicate(rule.trigger) {
            started = run(rule, reason: reason) || started
        }
        return started
    }

    // MARK: Execution

    /// Runs the rule's actions after its delay, 0.5 s apart. Returns false when the loop guard blocked it.
    @discardableResult
    private func run(_ rule: AutomationRule, reason: String) -> Bool {
        guard limiter.allows(rule.id) else {
            Log.warning(automationLog, "Rule “\(rule.name)” skipped: it already ran 3 times in the last minute (possible loop)")
            return false
        }
        limiter.record(rule.id)
        guard !rule.actions.isEmpty else { return false }
        Log.info(automationLog, "Rule “\(rule.name)” triggered (\(reason))")

        let sequence = ActionSequence(name: "Rule “\(rule.name)”")
        sequence.wait(max(0, rule.delay))
        for (index, action) in rule.actions.enumerated() {
            if index > 0 { sequence.wait(0.5) }
            sequence.thenAsync(action.label) { [weak self] next in
                guard let self, self.running else { next(0); return }
                // The rule may have been disabled or deleted while waiting.
                guard SettingsStore.shared.settings.rules.contains(where: { $0.id == rule.id && $0.enabled }) else {
                    Log.info(automationLog, "Rule “\(rule.name)” was disabled; skipping \(action.label)")
                    next(0)
                    return
                }
                self.execute(action, of: rule) { next(0) }
            }
        }
        // Configuration protection waits for the rule; afterwards it records the rule's layout changes
        // (or verifies the configuration when the rule changed none).
        protection.beginSuppression()
        registry.run(sequence) { [weak self] cancelled in
            Log.debug(automationLog, "Rule “\(rule.name)” \(cancelled ? "cancelled" : "finished")")
            self?.protection.endSuppression(verify: !cancelled)
        }
        return true
    }

    private func report(_ error: Error, _ rule: AutomationRule, _ action: RuleAction) {
        AppState.shared.report(error, context: "Rule “\(rule.name)” – \(action.label)")
    }

    private func attempt(_ rule: AutomationRule, _ action: RuleAction, _ block: () throws -> Void) {
        do { try block() } catch { report(error, rule, action) }
    }

    /// Executes one action; `done` is called when the next action may start.
    private func execute(_ action: RuleAction, of rule: AutomationRule, done: @escaping () -> Void) {
        guard Displays.servicesReady else { done(); return }
        let state = AppState.shared

        /// Online display for a key or a logged skip.
        func online(_ key: DisplayKey) -> DisplayInfo? {
            guard let info = state.display(key: key) else {
                Log.info(automationLog, "Rule “\(rule.name)”: \(Displays.name(forKey: key)) is not connected; skipping \(action.label)")
                return nil
            }
            return info
        }

        switch action {
        case .applyPreset(let presetID):
            guard SettingsStore.shared.settings.presets.contains(where: { $0.id == presetID }) else {
                report(EkranError("The preset used by this rule no longer exists."), rule, action)
                break
            }
            // Wait for the preset's step chain before the next action.
            presets.apply(presetID) { _ in done() }
            return

        case .disconnectDisplay(let key):
            if let info = online(key) {
                attempt(rule, action) { try actions.disconnect(info.id) }
            }

        case .reconnectDisplay(let key):
            if let disconnected = state.disconnectedDisplays.first(where: { $0.key == key }) {
                attempt(rule, action) { try Services.display.reconnect(disconnected.id) }
            } else {
                Log.info(automationLog, "Rule “\(rule.name)”: \(Displays.name(forKey: key)) is not disconnected")
            }

        case .reconnectAllDisplays:
            Services.display.reconnectAll()

        case .setMainDisplay(let key):
            if let info = online(key), Displays.mainInfo?.id != Displays.arrangementMember(for: info.id) {
                attempt(rule, action) { try actions.setMain(info.id) }
            }

        case .connectVirtualScreen(let configID):
            guard let config = SettingsStore.shared.settings.virtualScreens.first(where: { $0.id == configID }) else {
                report(EkranError("The virtual screen used by this rule no longer exists."), rule, action)
                break
            }
            if !Services.virtualScreens.isConnected(configID) {
                attempt(rule, action) {
                    guard Services.virtualScreens.isSupported else { throw EkranError("Virtual screens are not supported on this Mac.") }
                    _ = try Services.virtualScreens.connect(config.id)
                }
            }

        case .disconnectVirtualScreen(let configID):
            if Services.virtualScreens.isConnected(configID) {
                Services.virtualScreens.disconnect(configID)
            }

        case .setBrightness(let key, let value):
            let targets: [DisplayInfo]
            if let key {
                targets = online(key).map { [$0] } ?? []
            } else {
                targets = Displays.independentDisplays
            }
            // canControlBrightness: a monitor whose DDC support is still being detected takes the value too.
            for info in targets where Displays.canControlBrightness(info.id) {
                Services.brightness.setBrightness(value.clamped(to: 0...1), for: info.id, animated: true)
            }

        case .startPIP(let key):
            if let info = online(key), !Displays.hasDisplayPIP(info.id) {
                Services.stream.startPIP(source: Displays.contentSource(for: info.id), options: nil)
            }

        case .mirror(let key, let masterKey):
            if let info = online(key), let master = online(masterKey) {
                let masterID = Displays.arrangementMember(for: master.id)
                if info.id != master.id && info.mirrorMaster != masterID {
                    attempt(rule, action) {
                        try Services.display.mirror(info.id, of: masterID)
                        protection.noteUserChange()
                    }
                }
            }

        case .stopMirroring(let key):
            if let info = online(key), Displays.isRegularMirror(info) {
                attempt(rule, action) {
                    try Services.display.mirror(info.id, of: nil)
                    protection.noteUserChange()
                }
            }

        case .enableHiDPIMirror(let key):
            if let info = online(key) {
                let pending = AppState.shared.pendingHiDPISetups.contains(info.id)
                var shouldWait = pending
                if !pending, Services.virtualScreens.hiDPIMirrorHelper(for: info.id) == nil {
                    attempt(rule, action) {
                        try actions.enableHiDPI(info.id, width: nil, height: nil)
                        shouldWait = true
                    }
                }
                if shouldWait {
                    // The virtual screen service finishes the setup asynchronously; the next action needs the
                    // final topology (setup failures are reported by the service).
                    let id = info.id
                    let wait = ActionSequence(name: "Rule “\(rule.name)” – HiDPI on \(Displays.name(info))")
                    wait.waitUntil("wait for HiDPI mirroring", timeout: 10) { Displays.hiDPISetupSettled(id) }
                        .wait(1.0)
                    registry.run(wait) { _ in done() }
                    return
                }
            }

        case .setMode(let key, let spec):
            // The mode the user sees (the HiDPI helper's while HiDPI mirroring is active); risky modes are applied
            // tentatively and wait for the user's confirmation.
            if let info = online(key) {
                attempt(rule, action) { try actions.setResolution(spec, for: info.id) }
            }
        }
        done()
    }
}

import AppKit
import Carbon.HIToolbox
import EkranCore

/// Global keyboard shortcuts through Carbon `RegisterEventHotKey` (works without Accessibility access).
///
/// One application-level event handler maps hotkey IDs (signature 'EKRN', sequential IDs) back to their
/// bindings. Step actions (brightness / contrast / volume) auto-repeat while the shortcut is held, using the
/// system key-repeat timing. Main thread only.
final class HotkeyCenter {
    /// 'EKRN'
    static let signature: OSType = 0x454B_524E

    /// Called on the main thread when a shortcut fires (and on every auto-repeat tick).
    var onAction: ((HotkeyAction) -> Void)?

    private struct Registration {
        let id: UInt32
        let ref: EventHotKeyRef
        let binding: HotkeyBinding
        let combo: KeyCombo
    }

    private static let supportedModifiers: UInt32 =
        KeyCombo.carbonCommand | KeyCombo.carbonShift | KeyCombo.carbonOption | KeyCombo.carbonControl
    /// Safety net in case a key-up never arrives.
    private static let maxRepeatDuration: TimeInterval = 10

    private var handlerRef: EventHandlerRef?
    private var bindings: [HotkeyBinding] = []
    private var registrations: [UInt32: Registration] = [:]
    private var nextID: UInt32 = 1
    private(set) var isSuspended = false
    /// Combos we already told the user about (each problem is surfaced once).
    private var reportedConflicts = Set<KeyCombo>()
    private var reportedDuplicates = Set<KeyCombo>()

    private var repeatTimer: Timer?
    private var repeatingID: UInt32?

    deinit {
        shutdown()
    }

    var registeredCount: Int { registrations.count }

    /// Replaces the bindings and re-registers them (unless suspended).
    func update(bindings: [HotkeyBinding]) {
        self.bindings = bindings
        if !isSuspended { registerAll() }
    }

    /// While suspended no shortcut is registered (used while the UI records a new shortcut).
    func setSuspended(_ suspended: Bool) {
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        if suspended {
            unregisterAll()
            Log.debug("input", "Global shortcuts suspended (recording a shortcut)")
        } else {
            registerAll()
        }
    }

    /// Unregisters everything and removes the Carbon event handler.
    func shutdown() {
        unregisterAll()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    // MARK: - Registration

    private func registerAll() {
        unregisterAll()
        let active = bindings.filter { $0.enabled && $0.combo != nil }
        guard !active.isEmpty else {
            Log.debug("input", "No global shortcuts to register")
            return
        }
        guard installHandlerIfNeeded() else { return }

        var claimed: [KeyCombo: HotkeyBinding] = [:]
        var conflicts: [(combo: KeyCombo, binding: HotkeyBinding, status: OSStatus)] = []
        var duplicates: [(combo: KeyCombo, kept: HotkeyBinding, dropped: HotkeyBinding)] = []

        for binding in active {
            guard let raw = binding.combo else { continue }
            let combo = KeyCombo(keyCode: raw.keyCode, modifiers: raw.modifiers & Self.supportedModifiers)
            if let owner = claimed[combo] {
                duplicates.append((combo, owner, binding))
                continue
            }
            claimed[combo] = binding
            let id = makeID()
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(combo.keyCode, combo.modifiers,
                                             EventHotKeyID(signature: Self.signature, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                registrations[id] = Registration(id: id, ref: ref, binding: binding, combo: combo)
                reportedConflicts.remove(combo)
            } else {
                conflicts.append((combo, binding, status))
            }
        }

        Log.info("input", "Registered \(registrations.count) global shortcut(s)")
        report(conflicts: conflicts, duplicates: duplicates)
    }

    private func unregisterAll() {
        stopRepeating()
        for registration in registrations.values {
            UnregisterEventHotKey(registration.ref)
        }
        registrations.removeAll()
    }

    private func makeID() -> UInt32 {
        let id = nextID
        nextID = nextID == UInt32.max ? 1 : nextID + 1
        return id
    }

    private func installHandlerIfNeeded() -> Bool {
        if handlerRef != nil { return true }
        let specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), ekranHotKeyEventHandler, specs.count, specs,
                                         Unmanaged.passUnretained(self).toOpaque(), &ref)
        guard status == noErr, let ref else {
            Log.error("input", "Could not install the global shortcut handler (status \(status))")
            return false
        }
        handlerRef = ref
        return true
    }

    private func report(conflicts: [(combo: KeyCombo, binding: HotkeyBinding, status: OSStatus)],
                        duplicates: [(combo: KeyCombo, kept: HotkeyBinding, dropped: HotkeyBinding)]) {
        for item in conflicts {
            let reason = Int(item.status) == eventHotKeyExistsErr
                ? "it is already used by another app"
                : "the system rejected it (error \(item.status))"
            Log.error("input", "Could not register shortcut \(item.combo.displayString) for \"\(item.binding.action.label)\": \(reason)")
        }
        for item in duplicates {
            Log.warning("input", "Shortcut \(item.combo.displayString) is assigned to both \"\(item.kept.action.label)\" and \"\(item.dropped.action.label)\"; only the first is active")
        }

        let newConflicts = conflicts.filter { !reportedConflicts.contains($0.combo) }
        if !newConflicts.isEmpty {
            newConflicts.forEach { reportedConflicts.insert($0.combo) }
            let list = newConflicts.map { "\($0.combo.displayString) (\($0.binding.action.label))" }.joined(separator: ", ")
            let allTaken = newConflicts.allSatisfy { Int($0.status) == eventHotKeyExistsErr }
            let message: String
            if newConflicts.count == 1 {
                message = allTaken
                    ? "The shortcut \(list) is already used by another app and won't work."
                    : "The shortcut \(list) could not be registered."
            } else {
                message = allTaken
                    ? "These shortcuts are already used by other apps and won't work: \(list)."
                    : "These shortcuts could not be registered: \(list)."
            }
            AppState.shared.notify(message)
        }

        let newDuplicates = duplicates.filter { !reportedDuplicates.contains($0.combo) }
        if !newDuplicates.isEmpty {
            newDuplicates.forEach { reportedDuplicates.insert($0.combo) }
            let list = newDuplicates
                .map { "\($0.combo.displayString) is assigned to both “\($0.kept.action.label)” and “\($0.dropped.action.label)”" }
                .joined(separator: "; ")
            AppState.shared.notify("\(list). Only the first action will run.")
        }
    }

    // MARK: - Events

    fileprivate func handle(_ event: EventRef) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
        guard status == noErr, hotKeyID.signature == Self.signature,
              let registration = registrations[hotKeyID.id]
        else { return OSStatus(eventNotHandledErr) }

        switch Int(GetEventKind(event)) {
        case kEventHotKeyPressed:
            pressed(registration)
        case kEventHotKeyReleased:
            if repeatingID == registration.id { stopRepeating() }
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    private func pressed(_ registration: Registration) {
        let action = registration.binding.action
        Log.debug("input", "Shortcut \(registration.combo.displayString) → \(action.label)")
        // Run outside the Carbon dispatch so a slow action never stalls event delivery, and from the main RUN LOOP
        // (common modes), not the main dispatch queue: an action may open a modal alert or wait for main-queue work,
        // which must never start inside a main-queue block (see MainRunLoop).
        MainRunLoop.perform(inModes: [.common]) { [weak self] in self?.onAction?(action) }
        if Self.isRepeatable(action) {
            startRepeating(registration)
        } else {
            stopRepeating()
        }
    }

    // MARK: - Auto-repeat

    private static func isRepeatable(_ action: HotkeyAction) -> Bool {
        switch action {
        case .brightnessUp, .brightnessDown, .brightnessUpAll, .brightnessDownAll,
             .contrastUp, .contrastDown, .volumeUp, .volumeDown:
            return true
        default:
            return false
        }
    }

    private func startRepeating(_ registration: Registration) {
        stopRepeating()
        let delay = min(max(NSEvent.keyRepeatDelay, 0.2), 1.0)
        let interval = min(max(NSEvent.keyRepeatInterval, 0.05), 0.5)
        let deadline = Date().addingTimeInterval(Self.maxRepeatDuration)
        let id = registration.id
        let action = registration.binding.action
        let modifiers = registration.combo.modifiers

        // A run-loop timer in common modes, like the first action: repeats go on while a menu or a modal panel is
        // open and never wait behind a main-queue block.
        let timer = Timer(fire: Date().addingTimeInterval(delay), interval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.repeatingID == id, self.registrations[id] != nil, Date() < deadline,
                  Self.modifiersHeld(modifiers)
            else {
                self.stopRepeating()
                return
            }
            self.onAction?(action)
        }
        timer.tolerance = 0.005
        RunLoop.main.add(timer, forMode: .common)
        repeatingID = id
        repeatTimer = timer
    }

    private func stopRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatingID = nil
    }

    /// True while every modifier of the combo is still physically held (stops repeats if a key-up was missed).
    private static func modifiersHeld(_ carbonModifiers: UInt32) -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        if carbonModifiers & KeyCombo.carbonCommand != 0, !flags.contains(.maskCommand) { return false }
        if carbonModifiers & KeyCombo.carbonShift != 0, !flags.contains(.maskShift) { return false }
        if carbonModifiers & KeyCombo.carbonOption != 0, !flags.contains(.maskAlternate) { return false }
        if carbonModifiers & KeyCombo.carbonControl != 0, !flags.contains(.maskControl) { return false }
        return true
    }
}

/// Carbon event handler; `userData` is an unretained `HotkeyCenter` (removed before it is released).
private func ekranHotKeyEventHandler(_ nextHandler: EventHandlerCallRef?,
                                     _ event: EventRef?,
                                     _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    return Unmanaged<HotkeyCenter>.fromOpaque(userData).takeUnretainedValue().handle(event)
}

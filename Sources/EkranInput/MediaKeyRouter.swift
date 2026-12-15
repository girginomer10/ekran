import Foundation
import CoreGraphics
import EkranCore

/// Decides, on the event tap thread, what happens to every event the media key tap sees.
///
/// Ordinary keystrokes are decoded and returned untouched right away (no lock, no allocation); a shortcut (a key with
/// ⌘, ⌃ or ⌥ held) costs one lock to learn whether the brightness keys follow the focused window. Media keys are
/// decided from the current `MediaKeyRouting` snapshot; the work itself (brightness / volume steps with their OSD) is
/// handed to the main thread asynchronously, so the callback never waits for it.
///
/// One router per installed tap: its press state is confined to the tap thread and starts fresh with every tap.
final class MediaKeyRouter {
    /// What happens to a press, decided at key-down and kept for its auto-repeats and its key-up.
    private enum PressDecision {
        /// Left to macOS. `approachingXDR`: displays to re-read once macOS has applied the press (see
        /// MediaKeyRouting.displaysApproachingXDR).
        case passed(approachingXDR: [DisplayID])
        /// Swallowed. Auto-repeats act on the target resolved at key-down; nil = swallowed without any action (the
        /// duplicate report of a press handled through the other event source, or a mute repeat).
        case swallowed(MediaKeyTarget?)

        var swallows: Bool {
            if case .swallowed = self { return true }
            return false
        }
    }

    /// Modifiers that make a key-down a shortcut (⌘`, ⌘W, ⌃⌥→ …), which may move the focus to another window.
    private static let shortcutModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
    /// At most one shortcut hint per interval: the main thread looks again a little after the latest one anyway
    /// (FocusedWindowTracker.shortcutDelay is longer).
    private static let shortcutHintInterval: TimeInterval = 0.1

    private let store: MediaKeyRoutingStore
    private let perform: (MediaKeyAction) -> Void
    private let passedApproachingXDR: ([DisplayID]) -> Void
    private let passedBrightness: () -> Void
    private let shortcutTyped: () -> Void

    // Tap thread only.
    private var presses: [Int: PressDecision] = [:]
    /// Last brightness key-down handled, used to collapse a single press that a keyboard reports both as an
    /// NX_SYSDEFINED event and as a key event (keycode 144/145).
    private var lastBrightnessKeyDown: (key: MediaKey, isSystemDefined: Bool, uptime: TimeInterval, swallowed: Bool)?
    /// systemUptime of the last shortcut hint.
    private var lastShortcutHint: TimeInterval = -.infinity

    /// Every callback runs on the tap thread and must only hand its work to the main thread asynchronously.
    /// - Parameters:
    ///   - perform: receives every action.
    ///   - passedApproachingXDR: a brightness press went to macOS on displays approaching the XDR range.
    ///   - passedBrightness: a brightness key-down went to macOS while the keys follow the focused window. If the
    ///     snapshot's focused-window display was stale, the press went to the wrong display and nothing else will
    ///     reveal it (macOS handled the key): the main thread should look again.
    ///   - shortcutTyped: a key was pressed with ⌘, ⌃ or ⌥ held while the brightness keys follow the focused window;
    ///     it may move the focus without any event the main thread observes. At most one per `shortcutHintInterval`.
    init(store: MediaKeyRoutingStore,
         perform: @escaping (MediaKeyAction) -> Void,
         passedApproachingXDR: @escaping ([DisplayID]) -> Void,
         passedBrightness: @escaping () -> Void,
         shortcutTyped: @escaping () -> Void) {
        self.store = store
        self.perform = perform
        self.passedApproachingXDR = passedApproachingXDR
        self.passedBrightness = passedBrightness
        self.shortcutTyped = shortcutTyped
    }

    /// Event tap handler (tap thread). Returns true to swallow the event.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        guard let key = MediaKeyDecoder.decode(type: type, event: event,
                                               useF14F15: { store.current.keyboard.useF14F15ForBrightness })
        else {
            if type == .keyDown { noteShortcut(event) }
            return false
        }

        guard key.isDown else {
            // Swallow a key-up only when its key-down was swallowed.
            switch presses.removeValue(forKey: key.identity) {
            case .swallowed?:
                return true
            case .passed(let approachingXDR)?:
                // macOS applied the last step of this press now: re-read once more.
                if !approachingXDR.isEmpty { passedApproachingXDR(approachingXDR) }
                return false
            case nil:
                return false
            }
        }

        if let duplicate = duplicateBrightnessDecision(for: key) {
            // Same physical press already handled through the other event source: mirror that decision, act once.
            if presses[key.identity] == nil || !key.isRepeat {
                presses[key.identity] = duplicate ? .swallowed(nil) : .passed(approachingXDR: [])
            }
            return duplicate
        }

        let decision: PressDecision
        if key.isRepeat, let decided = presses[key.identity] {
            // Auto-repeat keeps the key-down decision and its targets for the whole press: no re-resolution.
            decision = decided
            if case .swallowed(let target?) = decided, key.key != .mute, store.current.handles(key.key) {
                perform(MediaKeyAction(key: key.key, fine: key.fine, target: target, isRepeat: true))
            }
        } else {
            let routing = store.current
            decision = decide(key, event: event, routing: routing)
            presses[key.identity] = decision
            switch decision {
            case .swallowed(let target?):
                perform(MediaKeyAction(key: key.key, fine: key.fine, target: target, isRepeat: false))
            case .passed(let approachingXDR) where key.key.isBrightness:
                if !approachingXDR.isEmpty { passedApproachingXDR(approachingXDR) }
                if routing.followsFocusedWindow { passedBrightness() }
            default:
                break
            }
        }
        let swallow = decision.swallows
        if key.key.isBrightness {
            lastBrightnessKeyDown = (key.key, key.isSystemDefined, ProcessInfo.processInfo.systemUptime, swallow)
        }
        return swallow
    }

    /// The decision taken for the same brightness key reported a few milliseconds earlier by the *other* event
    /// source (NX_SYSDEFINED vs key event), if any. A single source is never de-duplicated.
    private func duplicateBrightnessDecision(for key: MediaKeyEvent) -> Bool? {
        guard key.key.isBrightness, let last = lastBrightnessKeyDown,
              last.key == key.key, last.isSystemDefined != key.isSystemDefined,
              ProcessInfo.processInfo.systemUptime - last.uptime < 0.05
        else { return nil }
        return last.swallowed
    }

    /// A non-media key-down. With ⌘, ⌃ or ⌥ held it may move the focus (⌘` to another window of the app, ⌘W or ⌘M
    /// away from one, a window manager's "move to display"), which only the frontmost app's Accessibility
    /// notifications reveal — when it posts them. While the brightness keys follow the focused window, hint the main
    /// thread to look again. Plain typing returns before the lock.
    private func noteShortcut(_ event: CGEvent) {
        guard !event.flags.intersection(Self.shortcutModifiers).isEmpty, store.followsFocusedWindow else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastShortcutHint >= Self.shortcutHintInterval else { return }
        lastShortcutHint = now
        shortcutTyped()
    }

    // MARK: - Key-down decisions

    private func decide(_ key: MediaKeyEvent, event: CGEvent, routing: MediaKeyRouting) -> PressDecision {
        guard routing.handles(key.key) else { return .passed(approachingXDR: []) }
        // ⌥ + brightness / volume opens Displays / Sound settings in macOS — keep that shortcut working.
        if key.optionOnly { return .passed(approachingXDR: []) }
        if key.key.isBrightness {
            return decideBrightness(key, event: event, routing: routing)
        }
        return decideVolume(key, routing: routing)
    }

    private func decideBrightness(_ key: MediaKeyEvent, event: CGEvent, routing: MediaKeyRouting) -> PressDecision {
        let targets = routing.brightnessTargets(for: event)
        let direction = key.key.direction

        if routing.keyboard.passThroughForNativeDisplays, !targets.isEmpty,
           targets.allSatisfy({ routing.displays[$0]?.backend == .native }),
           !targets.contains(where: { routing.needsEkranForXDR($0, direction: direction) }) {
            // Built-in / Apple displays: macOS changes brightness itself and shows its own OSD.
            return .passed(approachingXDR: routing.displaysApproachingXDR(among: targets, direction: direction))
        }
        // Displays whose brightness Ekran cannot control are skipped; one whose backend is still being discovered
        // counts as controllable (the brightness service keeps the step for it). If none is left, macOS gets the key.
        let controllable = targets.filter { routing.displays[$0]?.canControlBrightness == true }
        guard !controllable.isEmpty else { return .passed(approachingXDR: []) }
        let followsFocus = routing.keyboard.brightnessKeysTarget == .displayWithFocusedWindow
        return .swallowed(.brightness(controllable, followsFocus: followsFocus))
    }

    private func decideVolume(_ key: MediaKeyEvent, routing: MediaKeyRouting) -> PressDecision {
        guard let target = routing.volumeTarget else { return .passed(approachingXDR: []) }
        // Mute toggles once per press: a repeat whose key-down was not seen is swallowed silently.
        if key.key == .mute && key.isRepeat { return .swallowed(nil) }
        return .swallowed(.volume(target))
    }
}

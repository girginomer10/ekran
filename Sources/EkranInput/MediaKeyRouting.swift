import Foundation
import CoreGraphics
import EkranCore

/// What a media key press acts on. Resolved once at key-down and reused for the auto-repeats of that press.
enum MediaKeyTarget: Equatable {
    /// Brightness keys: the displays to step. `followsFocus`: chosen by the "display with the focused window" rule
    /// from the snapshot, which may predate a focus change nothing has reported yet; the main thread checks that rule
    /// again at the key-down (KeyboardService.perform(_:)).
    case brightness([DisplayID], followsFocus: Bool)
    /// Volume / mute keys: the display whose DDC volume is driven.
    case volume(DisplayID)
}

/// Work the event tap thread hands to the main thread.
struct MediaKeyAction {
    var key: MediaKey
    /// ⌥⇧ held: fine steps.
    var fine: Bool
    var target: MediaKeyTarget
    /// An auto-repeat of a press whose key-down was already handed over (with the same target).
    var isRepeat: Bool
}

/// Everything the media key tap needs to decide, as one immutable value.
///
/// Built on the MAIN thread (`KeyboardService.makeRouting()`) from AppState, SettingsStore, the audio output monitor
/// and the focused-window tracker whenever one of them changes; read on the event tap thread through
/// `MediaKeyRoutingStore`. Resolving targets uses only this value plus thread-safe CoreGraphics geometry, so the tap
/// never touches main-thread state and never does I/O.
struct MediaKeyRouting {
    struct Display {
        var backend: BrightnessBackend
        /// DisplayControlState.canControlBrightness: a backend is resolved, or it is still being discovered (the
        /// brightness service keeps the request and applies it once the backend is known). Whether a display takes
        /// brightness keys is decided from this, never from `backend != .none`.
        var canControlBrightness: Bool
        var supportsXDR: Bool
        /// Current XDR boost factor (1 = off).
        var xdrBoost: Double
        /// Last known brightness 0...1 (AppState.controls: BrightnessService re-reads native panels periodically and
        /// publishes Ekran's own changes immediately).
        var brightness: Double
        /// DisplaySettings.xdrAllowed.
        var xdrAllowed: Bool
        /// Covered by a blackout overlay: it never takes the brightness keys (nothing on it is visible, the OSD
        /// included, and "all displays" must not change its hidden level).
        var isBlackedOut: Bool
    }

    var keyboard: KeyboardSettings
    /// BrightnessSettings.xdrInUnifiedRange.
    var xdrInUnifiedRange: Bool
    /// The brightness service is registered (it performs every key action).
    var hasBrightnessService: Bool
    /// Every online display Ekran knows (AppState.displays).
    var displays: [DisplayID: Display]
    /// Display ID as CoreGraphics reports it → the display that takes the brightness keys for it: a HiDPI helper → the
    /// physical panel it serves, a regular mirror → its master (identity otherwise).
    var keyTargets: [DisplayID: DisplayID]
    /// The main display (as a key target); nil when unknown.
    var mainDisplay: DisplayID?
    /// Targets for "all displays": every independently adjusted physical display.
    var allDisplays: [DisplayID]
    /// The display showing the focused window (as a key target); nil when unknown.
    var focusedWindowDisplay: DisplayID?
    /// The display whose DDC volume the volume keys drive; nil leaves them to macOS.
    var volumeTarget: DisplayID?

    /// Before the service starts / after it stopped: every event passes through.
    static let inactive = MediaKeyRouting(keyboard: KeyboardSettings(mediaKeysEnabled: false), xdrInUnifiedRange: false,
                                          hasBrightnessService: false, displays: [:], keyTargets: [:], mainDisplay: nil,
                                          allDisplays: [], focusedWindowDisplay: nil, volumeTarget: nil)

    /// The brightness keys act on the display with the focused window: the router then reports presses it leaves to
    /// macOS and shortcuts that may move the focus, so the main thread can keep `focusedWindowDisplay` current.
    var followsFocusedWindow: Bool {
        keyboard.mediaKeysEnabled && hasBrightnessService && keyboard.brightnessKeysTarget == .displayWithFocusedWindow
    }
}

// MARK: - Decisions (event tap thread)

extension MediaKeyRouting {
    /// Whether Ekran takes keys of this kind at all right now.
    func handles(_ key: MediaKey) -> Bool {
        guard keyboard.mediaKeysEnabled, hasBrightnessService else { return false }
        return key.isBrightness || keyboard.volumeKeysControlDisplays
    }

    /// The displays the brightness keys act on for a press, per KeyboardSettings.brightnessKeysTarget (the same rules
    /// as Services.keyTargetDisplays(), which reads main-thread state and therefore cannot be used here).
    func brightnessTargets(for event: CGEvent) -> [DisplayID] {
        let candidates: [DisplayID]
        switch keyboard.brightnessKeysTarget {
        case .allDisplays:
            candidates = allDisplays
        case .mainDisplay:
            candidates = [mainDisplay ?? displayUnderCursor(at: event)]
        case .displayWithFocusedWindow:
            candidates = [focusedWindowDisplay ?? displayUnderCursor(at: event)]
        case .displayUnderMouse:
            candidates = [displayUnderCursor(at: event)]
        }
        return candidates.filter { displays[$0]?.isBlackedOut != true }
    }

    /// A native display must still be driven by Ekran when its XDR boost is active (macOS would lower the panel
    /// brightness and leave the boost on) or when "up" at full SDR brightness should continue into the XDR range.
    /// Decided from the cached level: no DisplayServices I/O on the tap thread.
    func needsEkranForXDR(_ id: DisplayID, direction: Int) -> Bool {
        guard let display = displays[id], display.supportsXDR else { return false }
        if display.xdrBoost > 1.0001 { return true }
        return mayContinueIntoXDR(display, direction: direction) && display.brightness >= Self.fullBrightness
    }

    /// Displays among `targets` where "up" would continue into the XDR range once the panel reaches full brightness.
    /// When macOS handled such a press, their level is re-read early so the next press decides from a fresh value.
    func displaysApproachingXDR(among targets: [DisplayID], direction: Int) -> [DisplayID] {
        targets.filter { id in
            guard let display = displays[id] else { return false }
            return display.supportsXDR && display.xdrBoost <= 1.0001 && display.brightness < Self.fullBrightness
                && mayContinueIntoXDR(display, direction: direction)
        }
    }

    private static let fullBrightness = 0.995

    private func mayContinueIntoXDR(_ display: Display, direction: Int) -> Bool {
        direction > 0 && xdrInUnifiedRange && display.xdrAllowed
    }

    /// The display under the cursor when `event` happened, as a key target. CoreGraphics geometry is thread-safe;
    /// keyboard events carry the cursor location (the live cursor position is the fallback for an event without one).
    private func displayUnderCursor(at event: CGEvent) -> DisplayID {
        var location = event.location
        if location == .zero, let current = CGEvent(source: nil)?.location { location = current }
        var ids = Self.displays(at: location)
        if ids.isEmpty, let current = CGEvent(source: nil)?.location, current != location {
            ids = Self.displays(at: current)
        }
        // A mirror set reports all of its members at the same point: prefer one Ekran knows.
        if let known = ids.first(where: { keyTargets[$0] != nil }) { return keyTarget(for: known) }
        if let first = ids.first { return first }
        return mainDisplay ?? keyTarget(for: CGMainDisplayID())
    }

    private func keyTarget(for id: DisplayID) -> DisplayID {
        keyTargets[id] ?? id
    }

    private static func displays(at point: CGPoint) -> [DisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

// MARK: - Store

/// The current routing snapshot: replaced on the main thread, read on the event tap thread.
final class MediaKeyRoutingStore {
    private let lock = NSLock()
    private var value = MediaKeyRouting.inactive
    private var followsFocus = false

    var current: MediaKeyRouting {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    /// `current.followsFocusedWindow` without copying the snapshot (asked for every shortcut keystroke).
    var followsFocusedWindow: Bool {
        lock.lock()
        defer { lock.unlock() }
        return followsFocus
    }

    func update(_ routing: MediaKeyRouting) {
        let follows = routing.followsFocusedWindow
        var replaced = routing
        lock.lock()
        swap(&value, &replaced)
        followsFocus = follows
        lock.unlock()
        // `replaced` now holds the previous snapshot; it is released here, outside the lock.
    }
}

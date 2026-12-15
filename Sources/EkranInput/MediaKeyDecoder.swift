import AppKit
import CoreGraphics

/// A media key Ekran may handle.
enum MediaKey: Equatable {
    case brightnessUp
    case brightnessDown
    case volumeUp
    case volumeDown
    case mute

    var isBrightness: Bool { self == .brightnessUp || self == .brightnessDown }
    var isVolume: Bool { !isBrightness }

    /// +1 for "up" keys, -1 for "down" keys, 0 for mute.
    var direction: Int {
        switch self {
        case .brightnessUp, .volumeUp: return 1
        case .brightnessDown, .volumeDown: return -1
        case .mute: return 0
        }
    }
}

/// One decoded media key transition.
struct MediaKeyEvent {
    var key: MediaKey
    /// Identifies the physical key across its down / repeat / up events (system-defined key codes and
    /// keyboard virtual key codes live in separate ranges).
    var identity: Int
    var isDown: Bool
    var isRepeat: Bool
    /// ⌥⇧ held: quarter steps, like macOS.
    var fine: Bool
    /// Only ⌥ held: macOS opens Displays / Sound settings for this combination, so Ekran leaves it alone.
    var optionOnly: Bool
    /// From an NX_SYSDEFINED event (false: an ordinary key event).
    var isSystemDefined: Bool
}

/// Turns raw tap events into `MediaKeyEvent`s. Everything else returns nil as fast as possible —
/// the tap sees every keystroke. Pure functions of the event: safe on the event tap thread.
enum MediaKeyDecoder {
    /// NX_SYSDEFINED — media / aux control button events.
    static let systemDefinedEventType: UInt32 = 14
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS.
    static let auxControlButtonsSubtype: Int16 = 8

    // NX_KEYTYPE_* (IOKit/hidsystem/ev_keymap.h)
    static let nxKeySoundUp = 0
    static let nxKeySoundDown = 1
    static let nxKeyBrightnessUp = 2
    static let nxKeyBrightnessDown = 3
    static let nxKeyMute = 7

    // Virtual key codes delivered as ordinary key events.
    /// Brightness keys of newer Apple keyboards.
    static let keyCodeBrightnessUp: Int64 = 144
    static let keyCodeBrightnessDown: Int64 = 145
    /// kVK_F14 / kVK_F15 (Scroll Lock / Pause on PC keyboards) — optional brightness down / up.
    static let keyCodeF14: Int64 = 107
    static let keyCodeF15: Int64 = 113

    /// Offset separating keyboard key codes from NX key types in `MediaKeyEvent.identity`.
    private static let keyboardIdentityOffset = 1000

    /// NX_SYSDEFINED, keyDown and keyUp.
    static var eventMask: CGEventMask {
        (CGEventMask(1) << CGEventMask(systemDefinedEventType))
            | (CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue))
    }

    private static let userModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    private static let fineModifiers: CGEventFlags = [.maskAlternate, .maskShift]

    /// `useF14F15` is only evaluated for F14/F15 key events, so ordinary keystrokes never pay for it.
    static func decode(type: CGEventType, event: CGEvent, useF14F15: () -> Bool) -> MediaKeyEvent? {
        if type == .keyDown || type == .keyUp {
            return decodeKeyEvent(type: type, event: event, useF14F15: useF14F15)
        }
        if type.rawValue == systemDefinedEventType {
            return decodeSystemDefined(event)
        }
        return nil
    }

    private static func isFine(_ flags: CGEventFlags) -> Bool {
        flags.intersection(userModifiers) == fineModifiers
    }

    private static func isOptionOnly(_ flags: CGEventFlags) -> Bool {
        flags.intersection(userModifiers) == .maskAlternate
    }

    private static func decodeKeyEvent(type: CGEventType, event: CGEvent, useF14F15: () -> Bool) -> MediaKeyEvent? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let key: MediaKey
        switch keyCode {
        case keyCodeBrightnessUp:
            key = .brightnessUp
        case keyCodeBrightnessDown:
            key = .brightnessDown
        case keyCodeF15, keyCodeF14:
            guard useF14F15() else { return nil }
            // Only plain F14/F15 (or ⌥⇧ for fine steps) — never steal shortcuts like ⌘F14.
            let mods = event.flags.intersection(userModifiers)
            guard mods.isEmpty || mods == fineModifiers else { return nil }
            key = keyCode == keyCodeF15 ? .brightnessUp : .brightnessDown
        default:
            return nil
        }
        let flags = event.flags
        return MediaKeyEvent(key: key,
                             identity: keyboardIdentityOffset + Int(keyCode),
                             isDown: type == .keyDown,
                             isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                             fine: isFine(flags),
                             optionOnly: isOptionOnly(flags),
                             isSystemDefined: false)
    }

    private static func decodeSystemDefined(_ event: CGEvent) -> MediaKeyEvent? {
        guard let nsEvent = NSEvent(cgEvent: event),
              nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == auxControlButtonsSubtype
        else { return nil }
        let data1 = nsEvent.data1
        let keyType = (data1 & 0xFFFF_0000) >> 16
        let keyFlags = data1 & 0x0000_FFFF
        let key: MediaKey
        switch keyType {
        case nxKeySoundUp: key = .volumeUp
        case nxKeySoundDown: key = .volumeDown
        case nxKeyBrightnessUp: key = .brightnessUp
        case nxKeyBrightnessDown: key = .brightnessDown
        case nxKeyMute: key = .mute
        default: return nil
        }
        let state = (keyFlags & 0xFF00) >> 8
        let flags = event.flags
        return MediaKeyEvent(key: key,
                             identity: keyType,
                             isDown: state == 0x0A,
                             isRepeat: (keyFlags & 0x1) != 0,
                             fine: isFine(flags),
                             optionOnly: isOptionOnly(flags),
                             isSystemDefined: true)
    }
}

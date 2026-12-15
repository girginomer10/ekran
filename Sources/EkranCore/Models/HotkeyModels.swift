import Foundation

/// A keyboard shortcut. keyCode is a virtual key code (kVK_*); modifiers use Carbon masks
/// (cmdKey 0x100, shiftKey 0x200, optionKey 0x800, controlKey 0x1000).
public struct KeyCombo: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public static let carbonCommand: UInt32 = 0x0100
    public static let carbonShift: UInt32 = 0x0200
    public static let carbonOption: UInt32 = 0x0800
    public static let carbonControl: UInt32 = 0x1000

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Converts NSEvent.ModifierFlags raw value to Carbon modifier mask.
    public static func carbonModifiers(fromCocoa flags: UInt) -> UInt32 {
        var m: UInt32 = 0
        if flags & (1 << 20) != 0 { m |= carbonCommand }   // NSEvent.ModifierFlags.command
        if flags & (1 << 17) != 0 { m |= carbonShift }     // .shift
        if flags & (1 << 19) != 0 { m |= carbonOption }    // .option
        if flags & (1 << 18) != 0 { m |= carbonControl }   // .control
        return m
    }

    /// Human readable form, e.g. "⌃⌥⌘B".
    public var displayString: String {
        var s = ""
        if modifiers & KeyCombo.carbonControl != 0 { s += "⌃" }
        if modifiers & KeyCombo.carbonOption != 0 { s += "⌥" }
        if modifiers & KeyCombo.carbonShift != 0 { s += "⇧" }
        if modifiers & KeyCombo.carbonCommand != 0 { s += "⌘" }
        return s + KeyCombo.keyName(for: keyCode)
    }

    public static func keyName(for keyCode: UInt32) -> String {
        let names: [UInt32: String] = [
            0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G", 0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V",
            0x0B: "B", 0x0C: "Q", 0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1", 0x13: "2", 0x14: "3",
            0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=", 0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]",
            0x1F: "O", 0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P", 0x24: "↩", 0x25: "L", 0x26: "J", 0x27: "'", 0x28: "K",
            0x29: ";", 0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "N", 0x2E: "M", 0x2F: ".", 0x30: "⇥", 0x31: "Space",
            0x32: "`", 0x33: "⌫", 0x35: "⎋", 0x41: "Num .", 0x43: "Num *", 0x45: "Num +", 0x47: "Clear", 0x4B: "Num /",
            0x4C: "Num ↩", 0x4E: "Num -", 0x51: "Num =", 0x52: "Num 0", 0x53: "Num 1", 0x54: "Num 2", 0x55: "Num 3",
            0x56: "Num 4", 0x57: "Num 5", 0x58: "Num 6", 0x59: "Num 7", 0x5B: "Num 8", 0x5C: "Num 9",
            0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3", 0x64: "F8", 0x65: "F9", 0x67: "F11", 0x69: "F13", 0x6A: "F16",
            0x6B: "F14", 0x6D: "F10", 0x6F: "F12", 0x71: "F15", 0x72: "Help", 0x73: "↖", 0x74: "⇞", 0x75: "⌦", 0x76: "F4",
            0x77: "↘", 0x78: "F2", 0x79: "⇟", 0x7A: "F1", 0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
            0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
        ]
        return names[keyCode] ?? String(format: "Key%02X", keyCode)
    }
}

/// Things a global hotkey (or URL/CLI/rule) can trigger. Executed by AutomationServicing.perform(_:).
/// `DisplayKey?` = nil means "the display under the mouse cursor".
public enum HotkeyAction: Codable, Hashable, Sendable {
    case brightnessUp(DisplayKey?)
    case brightnessDown(DisplayKey?)
    case brightnessUpAll
    case brightnessDownAll
    case contrastUp(DisplayKey?)
    case contrastDown(DisplayKey?)
    case volumeUp(DisplayKey?)
    case volumeDown(DisplayKey?)
    case toggleMute(DisplayKey?)
    case toggleXDR(DisplayKey?)
    case toggleHDR(DisplayKey?)
    case togglePIP(DisplayKey?)
    case toggleVirtualScreen(UUID)
    case toggleHiDPIMirror(DisplayKey?)
    case nextResolution(DisplayKey?)
    case previousResolution(DisplayKey?)
    case applyPreset(UUID)
    case disconnectDisplay(DisplayKey?)
    case reconnectAllDisplays
    case toggleBlackout(DisplayKey?)
    case setMainDisplay(DisplayKey?)
    case rotate(DisplayKey?)
    case identifyDisplays
    case openMenu
    case openSettings
    /// DDC input source (VCP 0x60 value, see DDCInputSource / DisplaySettings.customInputSources).
    case setInputSource(DisplayKey?, UInt16)
    case setPowerMode(DisplayKey?, DDCPowerMode)
    /// A specific resolution / refresh rate (spec matched with DisplayModeSpec.bestMatch on the mode target).
    case setResolution(DisplayKey?, DisplayModeSpec)
    case stopMirroring
    case stopAllStreams
    case restoreSystemColors
    case toggleProtection

    public var label: String {
        switch self {
        case .brightnessUp: return "Brightness up"
        case .brightnessDown: return "Brightness down"
        case .brightnessUpAll: return "Brightness up (all displays)"
        case .brightnessDownAll: return "Brightness down (all displays)"
        case .contrastUp: return "Contrast up"
        case .contrastDown: return "Contrast down"
        case .volumeUp: return "Volume up"
        case .volumeDown: return "Volume down"
        case .toggleMute: return "Toggle mute"
        case .toggleXDR: return "Toggle XDR brightness"
        case .toggleHDR: return "Toggle HDR"
        case .togglePIP: return "Toggle Picture in Picture"
        case .toggleVirtualScreen: return "Toggle virtual screen"
        case .toggleHiDPIMirror: return "Toggle HiDPI"
        case .nextResolution: return "Next resolution"
        case .previousResolution: return "Previous resolution"
        case .applyPreset: return "Apply preset"
        case .disconnectDisplay: return "Disconnect display"
        case .reconnectAllDisplays: return "Reconnect all displays"
        case .toggleBlackout: return "Toggle blackout"
        case .setMainDisplay: return "Make main display"
        case .rotate: return "Rotate 90°"
        case .identifyDisplays: return "Identify displays"
        case .openMenu: return "Open Ekran menu"
        case .openSettings: return "Open settings"
        case .setInputSource: return "Switch input source"
        case .setPowerMode: return "Set power mode"
        case .setResolution: return "Set resolution"
        case .stopMirroring: return "Stop all mirroring"
        case .stopAllStreams: return "Close all PIP windows and streams"
        case .restoreSystemColors: return "Restore system colors"
        case .toggleProtection: return "Toggle configuration protection"
        }
    }

    /// Actions offered in the hotkey editor without extra parameters (display = under cursor).
    public static let simpleActions: [HotkeyAction] = [
        .brightnessUp(nil), .brightnessDown(nil), .brightnessUpAll, .brightnessDownAll, .contrastUp(nil), .contrastDown(nil),
        .volumeUp(nil), .volumeDown(nil), .toggleMute(nil), .toggleXDR(nil), .toggleHDR(nil), .togglePIP(nil),
        .toggleHiDPIMirror(nil), .nextResolution(nil), .previousResolution(nil), .disconnectDisplay(nil),
        .reconnectAllDisplays, .toggleBlackout(nil), .setMainDisplay(nil), .rotate(nil), .identifyDisplays,
        .openMenu, .openSettings, .stopMirroring, .stopAllStreams, .restoreSystemColors, .toggleProtection,
    ]
}

public struct HotkeyBinding: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var action: HotkeyAction
    public var combo: KeyCombo?
    public var enabled: Bool

    public init(id: UUID = UUID(), action: HotkeyAction, combo: KeyCombo? = nil, enabled: Bool = true) {
        self.id = id
        self.action = action
        self.combo = combo
        self.enabled = enabled
    }

    /// Defaults: ⌃⌥⌘↑/↓ brightness of the display under the cursor, ⌃⌥⌘I identify, ⌃⌥⌘D open menu.
    public static let defaults: [HotkeyBinding] = [
        HotkeyBinding(action: .brightnessUp(nil), combo: KeyCombo(keyCode: 0x7E, modifiers: KeyCombo.carbonControl | KeyCombo.carbonOption | KeyCombo.carbonCommand)),
        HotkeyBinding(action: .brightnessDown(nil), combo: KeyCombo(keyCode: 0x7D, modifiers: KeyCombo.carbonControl | KeyCombo.carbonOption | KeyCombo.carbonCommand)),
        HotkeyBinding(action: .identifyDisplays, combo: KeyCombo(keyCode: 0x22, modifiers: KeyCombo.carbonControl | KeyCombo.carbonOption | KeyCombo.carbonCommand)),
        HotkeyBinding(action: .openMenu, combo: KeyCombo(keyCode: 0x02, modifiers: KeyCombo.carbonControl | KeyCombo.carbonOption | KeyCombo.carbonCommand)),
        HotkeyBinding(action: .toggleXDR(nil), combo: nil, enabled: false),
        HotkeyBinding(action: .togglePIP(nil), combo: nil, enabled: false),
    ]
}

/// Which display brightness keys / unscoped actions target.
public enum KeyTarget: String, Codable, Sendable, CaseIterable, Identifiable {
    case displayUnderMouse, mainDisplay, displayWithFocusedWindow, allDisplays
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .displayUnderMouse: return "Display under the mouse"
        case .mainDisplay: return "Main display"
        case .displayWithFocusedWindow: return "Display with the focused window"
        case .allDisplays: return "All displays"
        }
    }
}

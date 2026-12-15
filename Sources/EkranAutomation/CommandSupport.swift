import AppKit
import CoreGraphics
import EkranCore

// MARK: - Help

public enum CommandHelp {
    public static let usage = """
    Ekran command line

    Usage: ekran <command> [arguments] [--option=value ...] [--json]

    Displays
      list                              Displays, virtual screens and disconnected displays
      get <property> [--display=D]      brightness | contrast | volume | input | resolution | xdr |
                                        hdr | underscan | presets | color | profile | info
                                        (every display when --display is omitted)
      set --display=D [options]         --brightness=0-100   --contrast=0-100   --volume=0-100
                                        --mute=on|off        --xdr=1.0-4.0|off|max
                                        --input=0x11|17|hdmi1|<input name>
                                        --resolution=WxH[@Hz][h]   (h = HiDPI, e.g. 1920x1080@60h)
                                        --keep               keep a risky resolution right away (no
                                                             "Keep this resolution?" panel or revert)
                                        --rotation=0|90|180|270    --hdr=on|off    --underscan=N
                                        --power=on|standby|suspend|off|hardoff     (DDC/CI)
                                        --preset=<name|number>     (reference preset)
                                        brightness, contrast and volume also take +10 or -10
      confirm [--display=D]             Keep a resolution that is waiting for confirmation
      revert [--display=D]              Undo it now (it reverts by itself after 15 seconds)
      toggle <feature> [--display=D]    hidpi | pip | xdr | hdr | blackout | mute
      connect --display=D               Reconnect a soft-disconnected display
      disconnect --display=D            Soft-disconnect a display (a real display always stays)
      reconnect [--display=D]           Reconnect one or every soft-disconnected display
      main --display=D                  Make D the main display
      mirror --display=D [--of=M]       Mirror D to M (without --of: stop mirroring D)
      rotate [0|90|180|270] --display=D Rotate D (default: another 90°)
      hidpi [on|off|toggle] [--display=D] [--resolution=WxH]
                                        HiDPI on any display (optional "looks like" size)
      identify                          Show display names on screen

    Color
      color --display=D [options]       --gamma=0.3-3.0   --contrast=0.5-1.5   --temperature=1900-10000
                                        --red=0-100   --green=0-100   --blue=0-100   --black=0-30
                                        --invert=on|off   --reset   (no options: show the values)
      profile list [--display=D]        Installed ICC profiles (* = used by D)
      profile set --display=D --name=N | --path=P | --factory
                                        Use an ICC profile (--factory: the display's own profile)
      colors restore                    Restore the system colors (gamma tables, overlays)

    DDC/CI
      ddc get --display=D --code=C      Read a VCP code: current and maximum value
      ddc set --display=D --code=C --value=N [--force]
                                        Write a VCP code (0x04, 0x05, 0x08, 0x60, 0xD6 need --force)
      ddc capabilities --display=D      The monitor's capabilities string
                                        C = 0x10 style hex code or a name (brightness, input…)

    Virtual screens and presets
      virtual list
      virtual connect|disconnect|toggle|delete [--name=N | --id=UUID]
      virtual create --name=N --width=W --height=H [--hidpi] [--refresh=Hz] [--connect]
                                        Size in points (320-8192); --hidpi adds 2x modes
      preset list
      preset apply|save|delete [--name=N | --id=UUID]
                                        save with an existing name updates that preset

    Sidecar
      sidecar list
      sidecar connect|disconnect [--name=N]

    Picture in Picture and streaming
      pip start [--display=D | --window=W] [--target=T] [options]
                                        PIP window of a display or of one window; with --target the
                                        display is streamed full-screen onto T. W = window ID or
                                        part of the app name or title (see pip windows).
                                        --crop=x,y,w,h    fractions (0,0,0.5,1), percentages
                                                          (0,0,50%,100%) or points (0,0,960,1080)
                                        --flip=h|v|hv     --rotation=0|90|180|270   --opacity=0.1-1
                                        --fps=1-240       --click-through=on|off
      pip list                          Running PIP windows and streams
      pip windows                       Windows that can be shown in Picture in Picture
      pip stop [--display=D] [--target=T] [--window=W] [--all]
                                        Stop the matching sessions (no option: stop everything)

    App
      protection on|off|status          Configuration protection
      settings [--tab=TAB] [--display=D]
                                        Open settings. \(tabList)
      menu                              Open the Ekran menu
      version                           Show the version
      help                              Show this help
      quit                              Quit Ekran (returns once it has exited)

    D, M and T can be main, builtin, mouse, a display ID, a DisplayKey (UUID) or part of a display
    name or alias; get, set, toggle, color, confirm and revert also accept "all". Without --display,
    toggle, hidpi and pip use the main display. N (virtual screens, presets, iPads) may be part of
    a name and can also be given as an argument: ekran preset apply Desk. Add --json for
    machine-readable output.

    URL scheme: ekran://<command>[/<argument>...]?option=value
      e.g. ekran://set?display=main&brightness=50     ekran://toggle/hidpi?display=mouse
      Links that change something ask for permission before they run. The prompt names the displays
      and items the link changes (mouse = the display under the pointer when the link was opened),
      and exactly those are changed.
    """

    /// Result of a command answered locally by the CLI (`help`, `version`, `<command> --help`).
    public struct LocalResponse {
        public let ok: Bool
        public let output: String
        public let error: String?

        public init(ok: Bool, output: String, error: String? = nil) {
            self.ok = ok
            self.output = output
            self.error = error
        }
    }

    /// Why `request` can't run (unknown command, subcommand, property, feature or option; missing required option;
    /// malformed option or argument value; invalid option combination; too many arguments), worded as Ekran would
    /// answer it; nil when it is well-formed. Pure (no app state, no services), so the command line tool can reject
    /// syntax and usage errors before it starts or contacts Ekran. Values that need live state (whether a display,
    /// resolution, preset, virtual screen, iPad, profile or window exists…) are checked when the command runs.
    public static func problem(with request: CommandRequest) -> String? {
        CommandExecutor.problem(with: request)
    }

    /// True when a switch flag's value (such as `--json` or `--json=enabled`) selects the enabled state, matching
    /// `CommandExecutor.prepare` validation.
    public static func isTruthyFlagValue(_ raw: String?) -> Bool {
        CommandValues.isTruthy(raw)
    }

    /// Answers `help` (including `<command> [subcommand] --help` / `-h`) and `version` locally without starting Ekran;
    /// returns nil for every other command. Reuses `CommandExecutor.prepare` so `--json` and usage errors match the
    /// rest of the CLI.
    public static func localResponse(for request: CommandRequest, version: String, build: String) -> LocalResponse? {
        CommandExecutor.localResponse(for: request, version: version, build: build)
    }

    /// "TAB: general, displays, …" wrapped onto continuation lines aligned with the description column.
    private static var tabList: String {
        let indent = String(repeating: " ", count: 36)
        var lines = ["TAB:"]
        for (index, tab) in SettingsTab.allCases.enumerated() {
            let word = tab.rawValue + (index == SettingsTab.allCases.count - 1 ? "" : ",")
            if lines[lines.count - 1].count + 1 + word.count > 48 {
                lines.append(word)
            } else {
                lines[lines.count - 1] += " " + word
            }
        }
        return lines.joined(separator: "\n" + indent)
    }
}

// MARK: - Display selectors

enum SelectorMatch {
    case online([DisplayInfo])
    case disconnected(DisconnectedDisplay)
}

/// Resolves the D in `--display=D`: main | builtin | mouse | all | numeric ID | DisplayKey | name/alias substring.
enum DisplaySelector {
    static func match(_ raw: String, allowAll: Bool) throws -> SelectorMatch {
        let text = raw.trimmed
        guard !text.isEmpty, text.lowercased() != "true" else {
            throw EkranError("Missing display. Use --display=main, builtin, mouse, a display ID or a name.")
        }
        let state = AppState.shared
        func physicalInfo(_ id: DisplayID) -> DisplayInfo? { state.display(Displays.physical(for: id)) ?? state.display(id) }

        switch text.lowercased() {
        case "main":
            guard let main = Displays.mainInfo, let info = physicalInfo(main.id) else {
                throw EkranError("No main display was found.")
            }
            return .online([info])
        case "builtin", "built-in", "internal":
            if let info = state.displays.first(where: \.isBuiltIn) { return .online([info]) }
            // A soft-disconnected panel stays online for the window server, so it still reports itself as built-in.
            if let disconnected = state.disconnectedDisplays.first(where: { CGDisplayIsBuiltin($0.id) == 1 }) {
                return .disconnected(disconnected)
            }
            throw EkranError("No built-in display is connected.")
        case "mouse", "cursor":
            guard let info = physicalInfo(DisplayGeometry.displayUnderMouse()) else {
                throw EkranError("No display was found under the mouse cursor.")
            }
            return .online([info])
        case "all":
            guard allowAll else { throw EkranError("“all” can't be used here — choose one display.") }
            let all = Displays.independentDisplays
            guard !all.isEmpty else { throw EkranError("No displays are online.") }
            return .online(all)
        default:
            break
        }

        if let number = UInt32(text) {
            if let info = state.displays.first(where: { $0.id == number }) { return .online([physicalInfo(info.id) ?? info]) }
            if let disconnected = state.disconnectedDisplays.first(where: { $0.id == number }) { return .disconnected(disconnected) }
            throw EkranError("No display has ID \(number). Run 'ekran list' to see display IDs.")
        }
        if let info = state.displays.first(where: { $0.key.rawValue.caseInsensitiveCompare(text) == .orderedSame }) {
            return .online([physicalInfo(info.id) ?? info])
        }
        if let disconnected = state.disconnectedDisplays.first(where: { $0.key.rawValue.caseInsensitiveCompare(text) == .orderedSame }) {
            return .disconnected(disconnected)
        }
        // The DisplayKey of a display that is not here (e.g. pinned by a link prompt, then unplugged).
        if let key = SettingsStore.shared.settings.displays.keys.first(where: { $0.rawValue.caseInsensitiveCompare(text) == .orderedSame }) {
            throw EkranError("\(Displays.name(forKey: key)) is not connected.")
        }
        if UUID(uuidString: text) != nil {
            throw EkranError("No connected display has the DisplayKey \(text). Run 'ekran list' to see the displays.")
        }

        // Names and aliases.
        struct Candidate {
            let label: String
            let names: [String]
            let match: SelectorMatch
        }
        let aliases = SettingsStore.shared.settings.displays
        var candidates: [Candidate] = Displays.userDisplays.map { info in
            var names = [info.name]
            if let alias = aliases[info.key]?.alias, !alias.isEmpty { names.append(alias) }
            return Candidate(label: "[\(info.id)] \(Displays.name(info))", names: names, match: .online([info]))
        }
        candidates += state.disconnectedDisplays.map { d in
            var names = [d.name]
            if let alias = aliases[d.key]?.alias, !alias.isEmpty { names.append(alias) }
            return Candidate(label: "[\(d.id)] \(d.name) (disconnected)", names: names, match: .disconnected(d))
        }
        func ambiguous(_ list: [Candidate]) -> EkranError {
            EkranError("“\(text)” matches several displays: \(list.map(\.label).joined(separator: ", ")). Use the display ID instead.")
        }
        let exact = candidates.filter { $0.names.contains { $0.caseInsensitiveCompare(text) == .orderedSame } }
        if exact.count == 1 { return exact[0].match }
        if exact.count > 1 { throw ambiguous(exact) }
        let partial = candidates.filter {
            $0.names.contains { $0.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        if partial.count == 1 { return partial[0].match }
        if partial.count > 1 { throw ambiguous(partial) }
        throw EkranError("No display matches “\(text)”. Use main, builtin, mouse, a display ID, a DisplayKey or part of a name (see 'ekran list').")
    }

    /// Online displays for a selector (a disconnected match is an error).
    static func online(_ raw: String, allowAll: Bool) throws -> [DisplayInfo] {
        switch try match(raw, allowAll: allowAll) {
        case .online(let list):
            return list
        case .disconnected(let d):
            throw EkranError("\(d.name) is disconnected. Reconnect it with: ekran connect --display=\(d.id)")
        }
    }

    static func single(_ raw: String) throws -> DisplayInfo {
        guard let info = try online(raw, allowAll: false).first else { throw EkranError("No display matches “\(raw)”.") }
        return info
    }
}

// MARK: - Value parsing

enum CommandValues {
    enum Level {
        case absolute(Double)
        case relative(Double)

        func resolve(current: Double) -> Double {
            switch self {
            case .absolute(let v): return v.clamped(to: 0...1)
            case .relative(let d): return (current + d).clamped(to: 0...1)
            }
        }
    }

    /// "50", "50%", "+10", "-10" (percent) → fraction.
    static func level(_ name: String, _ raw: String) throws -> Level {
        var s = raw.trimmed
        if s.hasSuffix("%") { s.removeLast() }
        let relative = s.hasPrefix("+") || (s.hasPrefix("-") && s.count > 1)
        guard let number = Double(s), number.isFinite else {
            throw EkranError("--\(name) must be a number from 0 to 100 (or a relative change like +10 or -10).")
        }
        if relative { return .relative(number / 100) }
        guard (0...100).contains(number) else { throw EkranError("--\(name) must be between 0 and 100.") }
        return .absolute(number / 100)
    }

    static func bool(_ name: String, _ raw: String) throws -> Bool {
        guard let value = boolValue(raw) else { throw EkranError("--\(name) must be on or off.") }
        return value
    }

    static func boolValue(_ raw: String) -> Bool? {
        switch raw.trimmed.lowercased() {
        case "on", "true", "yes", "1", "enable", "enabled": return true
        case "off", "false", "no", "0", "disable", "disabled": return false
        default: return nil
        }
    }

    static func isTruthy(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmed
        return trimmed.isEmpty || boolValue(trimmed) == true
    }

    /// 0, 90, 180 or 270 (other multiples of 90 are normalized). `option` names the option in errors; nil = argument.
    static func rotation(_ raw: String, option: String? = "rotation") throws -> Int {
        let s = raw.trimmed.replacingOccurrences(of: "°", with: "")
        guard let degrees = Int(s), degrees % 90 == 0 else {
            throw EkranError("\(option.map { "--\($0)" } ?? "The rotation") must be 0, 90, 180 or 270.")
        }
        return ((degrees % 360) + 360) % 360
    }

    /// XDR boost factor 1.0...4.0; "off" = 1, "max"/"on" = -1 (the display's maximum).
    static func xdr(_ raw: String) throws -> Double {
        var s = raw.trimmed.lowercased()
        switch s {
        case "off", "none": return 1
        case "max", "on", "maximum": return -1
        default: break
        }
        if s.hasSuffix("x") || s.hasSuffix("×") { s.removeLast() }
        guard let value = Double(s), value.isFinite, (1...4).contains(value) else {
            throw EkranError("--xdr must be a boost factor from 1.0 (off) to 4.0, or off/max.")
        }
        return value
    }

    enum Input {
        case value(UInt16)
        case name(String)
    }

    /// "0x11", "17", or an input name ("hdmi1", "displayport1", "usbc", a custom name…).
    static func input(_ raw: String) throws -> Input {
        let s = raw.trimmed.lowercased()
        guard !s.isEmpty, s != "true" else { throw EkranError("--input needs a value like 0x11, 17 or hdmi1.") }
        if s.hasPrefix("0x") {
            guard let value = UInt16(s.dropFirst(2), radix: 16) else { throw EkranError("--input: “\(raw)” is not a valid hex value.") }
            return .value(value)
        }
        if let value = UInt16(s) { return .value(value) }
        let compact = compactName(s)
        if let source = DDCInputSource.allCases.first(where: { compactName($0.name) == compact }) { return .value(source.rawValue) }
        let aliases: [String: UInt16] = ["hdmi": 0x11, "dp": 0x0F, "dp1": 0x0F, "dp2": 0x10, "displayport": 0x0F,
                                         "usbc": 0x1B, "typec": 0x1B, "vga": 0x01, "dvi": 0x03]
        if let value = aliases[compact] { return .value(value) }
        return .name(raw.trimmed)
    }

    static func compactName(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Resolves a custom input name against the display's DisplaySettings.inputSourceNames.
    static func inputValue(_ input: Input, for key: DisplayKey) throws -> UInt16 {
        switch input {
        case .value(let v):
            return v
        case .name(let name):
            let names = SettingsStore.shared.displaySettings(for: key).inputSourceNames
            for (rawKey, label) in names where compactName(label) == compactName(name) {
                let k = rawKey.trimmed.lowercased()
                if k.hasPrefix("0x"), let v = UInt16(k.dropFirst(2), radix: 16) { return v }
                if let v = UInt16(k) { return v }
            }
            throw EkranError("Unknown input “\(name)”. Use a VCP value like 0x11 or 17, or a name like hdmi1, displayport1, usbc.")
        }
    }

    /// DDC power mode: on, standby, suspend, off (DPM) or hardoff.
    static func powerMode(_ raw: String) throws -> DDCPowerMode {
        switch compactName(raw) {
        case "on", "wake": return .on
        case "standby", "sleep": return .standby
        case "suspend": return .suspend
        case "off", "dpm", "dpmoff": return .off
        case "hardoff", "poweroff": return .hardOff
        default: throw EkranError("--power must be on, standby, suspend, off or hardoff.")
        }
    }

    /// A VCP code: 0x-prefixed hex (0x10) or a known name (brightness, contrast, volume, input, power…).
    static func vcpCode(_ raw: String) throws -> VCPCode {
        let s = raw.trimmed.lowercased()
        if s.hasPrefix("0x") {
            guard s.count > 2, s.count <= 4, let value = UInt8(s.dropFirst(2), radix: 16) else {
                throw EkranError("--code: “\(raw)” is not a VCP code. Use a hex code from 0x00 to 0xFF, e.g. 0x10.")
            }
            return VCPCode(value)
        }
        let aliases: [String: VCPCode] = ["input": .inputSource, "inputsource": .inputSource, "volume": .audioVolume,
                                          "mute": .audioMute, "power": .powerMode, "powermode": .powerMode,
                                          "brightness": .brightness, "contrast": .contrast, "sharpness": .sharpness]
        let compact = compactName(s)
        if let code = aliases[compact] ?? VCPCode.known.first(where: { compactName($0.name) == compact }) { return code }
        if s.allSatisfy(\.isNumber) {
            throw EkranError("--code: write VCP codes in hex with 0x (e.g. 0x10 for brightness), so “\(raw)” can't be misread.")
        }
        throw EkranError("--code: unknown VCP code “\(raw)”. Use a hex code like 0x10 or a name like brightness, contrast, volume, input or power.")
    }

    /// A raw VCP value: 0...65535 (decimal or 0x hex).
    static func vcpValue(_ raw: String) throws -> UInt16 {
        let s = raw.trimmed.lowercased()
        let value: UInt16? = s.hasPrefix("0x") ? UInt16(s.dropFirst(2), radix: 16) : UInt16(s)
        guard let value else { throw EkranError("--value must be a number from 0 to 65535 (decimal or 0x hex).") }
        return value
    }

    /// A decimal in `range` (e.g. --gamma=1.2).
    static func decimal(_ name: String, _ raw: String, in range: ClosedRange<Double>) throws -> Double {
        guard let value = Double(raw.trimmed), value.isFinite, range.contains(value) else {
            throw EkranError("--\(name) must be a number from \(number(range.lowerBound)) to \(number(range.upperBound)).")
        }
        return value
    }

    /// A percentage in `range` (0...100 scale, "%" optional) → fraction.
    static func percent(_ name: String, _ raw: String, in range: ClosedRange<Double>) throws -> Double {
        var s = raw.trimmed
        if s.hasSuffix("%") { s.removeLast() }
        guard let value = Double(s), value.isFinite, range.contains(value) else {
            throw EkranError("--\(name) must be a percentage from \(number(range.lowerBound)) to \(number(range.upperBound)).")
        }
        return value / 100
    }

    /// Color temperature in Kelvin (1900...10000, "K" optional).
    static func kelvin(_ raw: String) throws -> Double {
        var s = raw.trimmed.lowercased()
        if s.hasSuffix("k") { s.removeLast() }
        guard let value = Double(s), value.isFinite, (1900...10000).contains(value) else {
            throw EkranError("--temperature must be a color temperature from 1900 to 10000 (Kelvin; 6500 = neutral).")
        }
        return value
    }

    /// Integer in `range`.
    static func integer(_ name: String, _ raw: String, in range: ClosedRange<Int>) throws -> Int {
        guard let value = Int(raw.trimmed), range.contains(value) else {
            throw EkranError("--\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound).")
        }
        return value
    }

    /// PIP opacity 0.1...1 ("50%" accepted).
    static func opacity(_ raw: String) throws -> Double {
        var s = raw.trimmed
        let isPercent = s.hasSuffix("%")
        if isPercent { s.removeLast() }
        guard var value = Double(s), value.isFinite else {
            throw EkranError("--opacity must be from 0.1 to 1 (or 10% to 100%).")
        }
        if isPercent { value /= 100 }
        guard (0.1...1).contains(value) else { throw EkranError("--opacity must be from 0.1 to 1 (or 10% to 100%).") }
        return value
    }

    /// --flip=h|v|hv|none → (horizontal, vertical).
    static func flip(_ raw: String) throws -> (horizontal: Bool, vertical: Bool) {
        switch compactName(raw) {
        case "h", "horizontal", "x": return (true, false)
        case "v", "vertical", "y": return (false, true)
        case "hv", "vh", "both", "xy": return (true, true)
        case "none", "off", "no": return (false, false)
        default: throw EkranError("--flip must be h, v, hv or none.")
        }
    }

    /// Parsed `--crop=x,y,w,h` before source dimensions are known: fractions and percentages are already validated as
    /// normalized rects; point crops are checked for shape/positivity locally and checked against `sourceSize` at run time.
    enum CropSpec {
        case normalized(NormalizedRect)
        case points(x: Double, y: Double, width: Double, height: Double)

        func resolve(sourceSize: CGSize?) throws -> NormalizedRect {
            switch self {
            case .normalized(let rect):
                return rect
            case .points(let x, let y, let width, let height):
                guard let size = sourceSize, size.width > 0, size.height > 0 else {
                    throw EkranError("--crop in points needs a source of known size; use fractions or percentages instead.")
                }
                return try CommandValues.validateNormalizedCrop(
                    NormalizedRect(x: x / Double(size.width), y: y / Double(size.height),
                                   width: width / Double(size.width), height: height / Double(size.height))
                )
            }
        }
    }

    /// Parses and validates `--crop=x,y,w,h` without needing `sourceSize` (points are checked against the source later).
    static func parseCrop(_ raw: String) throws -> CropSpec {
        let usage = "--crop must be x,y,width,height as fractions (0,0,0.5,1), percentages (0,0,50%,100%) or points of the source (0,0,960,1080)."
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmed }
        guard parts.count == 4 else { throw EkranError(usage) }
        let isPercent = parts.contains { $0.hasSuffix("%") }
        var values: [Double] = []
        for part in parts {
            var s = part
            if s.hasSuffix("%") { s.removeLast() }
            guard let value = Double(s), value.isFinite, value >= 0 else { throw EkranError(usage) }
            values.append(value)
        }
        if isPercent {
            let rect = NormalizedRect(x: values[0] / 100, y: values[1] / 100, width: values[2] / 100, height: values[3] / 100)
            return .normalized(try validateNormalizedCrop(rect))
        }
        if values.allSatisfy({ $0 <= 1 }) {
            let rect = NormalizedRect(x: values[0], y: values[1], width: values[2], height: values[3])
            return .normalized(try validateNormalizedCrop(rect))
        }
        guard values[2] > 0, values[3] > 0 else {
            throw EkranError("--crop: the cropped area must be at least 5% of the source in each direction.")
        }
        return .points(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    /// --crop=x,y,w,h as fractions of the source (0,0,0.5,1), percentages (0,0,50%,100%) or points of the source
    /// (needs `sourceSize`). Every side must stay inside the source and be at least 5% of it.
    static func crop(_ raw: String, sourceSize: CGSize?) throws -> NormalizedRect {
        try parseCrop(raw).resolve(sourceSize: sourceSize)
    }

    private static func validateNormalizedCrop(_ input: NormalizedRect) throws -> NormalizedRect {
        var rect = input
        let tolerance = 0.0005
        guard rect.width >= 0.05, rect.height >= 0.05 else {
            throw EkranError("--crop: the cropped area must be at least 5% of the source in each direction.")
        }
        guard rect.x + rect.width <= 1 + tolerance, rect.y + rect.height <= 1 + tolerance else {
            throw EkranError("--crop: the cropped area must stay inside the source (x + width and y + height at most 100%).")
        }
        rect.width = min(rect.width, 1 - rect.x)
        rect.height = min(rect.height, 1 - rect.y)
        return rect
    }

    /// "1", "0.5", "2.25" (no trailing zeros).
    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
    }

    /// Closest candidate within a small edit distance ("Did you mean…").
    static func suggestion(_ word: String, among candidates: [String]) -> String? {
        let w = Array(word.lowercased())
        guard !w.isEmpty else { return nil }
        var best: (String, Int)?
        for candidate in candidates {
            let c = Array(candidate.lowercased())
            var previous = Array(0...c.count)
            for i in 1...w.count {
                var current = [i] + Array(repeating: 0, count: c.count)
                for j in stride(from: 1, through: c.count, by: 1) {
                    current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (w[i - 1] == c[j - 1] ? 0 : 1))
                }
                previous = current
            }
            let distance = previous[c.count]
            if best == nil || distance < best!.1 { best = (candidate, distance) }
        }
        guard let best, best.1 <= 2, best.1 < w.count else { return nil }
        return best.0
    }

    /// SettingsTab from a raw value, title or common alias (case-insensitive).
    static func settingsTab(_ raw: String) -> SettingsTab? {
        let compact = compactName(raw)
        if let tab = SettingsTab.allCases.first(where: { compactName($0.rawValue) == compact || compactName($0.title) == compact }) {
            return tab
        }
        let aliases: [String: SettingsTab] = ["virtual": .virtualScreens, "virtualscreen": .virtualScreens, "rules": .presets,
                                              "automation": .presets, "pictureinpicture": .pip, "stream": .pip,
                                              "hotkeys": .keyboard, "shortcuts": .keyboard, "display": .displays]
        return aliases[compact]
    }
}

// MARK: - Windows (Picture in Picture)

/// On-screen windows that can be shown in a single-window Picture in Picture, straight from the window server
/// (synchronous, so commands can answer right away). Same rules as StreamServicing.listCapturableWindows: normal
/// window layer, visible, at least 40 points per side, a title or an owning app, not Ekran's own — front to back.
enum WindowList {
    static func capturable() -> [CapturableWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { entry -> CapturableWindowInfo? in
            guard let number = entry[kCGWindowNumber as String] as? NSNumber,
                  let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 == 0,
                  frame.width >= 40, frame.height >= 40
            else { return nil }
            let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard pid != ownPID else { return nil }
            if let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { return nil }
            let title = (entry[kCGWindowName as String] as? String ?? "").trimmed
            let appName = (entry[kCGWindowOwnerName as String] as? String ?? "").trimmed
            guard !title.isEmpty || !appName.isEmpty else { return nil }
            let bundleID = pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
            return CapturableWindowInfo(windowID: number.uint32Value, title: title, appName: appName, bundleID: bundleID, frame: frame)
        }
    }

    /// Finds a window by ID or by part of "App — Title" (case-insensitive). Throws a helpful error otherwise.
    static func find(_ raw: String, in windows: [CapturableWindowInfo]) throws -> CapturableWindowInfo {
        let text = raw.trimmed
        guard !text.isEmpty, text.lowercased() != "true" else {
            throw EkranError("--window needs a window ID or part of the app name or title (see 'ekran pip windows').")
        }
        if let id = UInt32(text) {
            if let window = windows.first(where: { $0.windowID == id }) { return window }
            throw EkranError("No capturable window has ID \(id). Run 'ekran pip windows'.")
        }
        let exact = windows.filter {
            $0.displayName.caseInsensitiveCompare(text) == .orderedSame || $0.title.caseInsensitiveCompare(text) == .orderedSame
                || $0.appName.caseInsensitiveCompare(text) == .orderedSame
        }
        let matches = exact.isEmpty
            ? windows.filter { $0.displayName.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            : exact
        if matches.count == 1 { return matches[0] }
        if matches.isEmpty { throw EkranError("No capturable window matches “\(text)”. Run 'ekran pip windows'.") }
        // The frontmost window of a single app is the natural pick ("Safari" with several Safari windows).
        if Set(matches.map(\.appName)).count == 1, exact.contains(where: { $0.appName.caseInsensitiveCompare(text) == .orderedSame }) {
            return matches[0]
        }
        let listed = matches.prefix(6).map { "[\($0.windowID)] \($0.displayName)" }.joined(separator: ", ")
        throw EkranError("“\(text)” matches several windows: \(listed)\(matches.count > 6 ? ", …" : ""). Use the window ID instead.")
    }
}

// MARK: - Output

enum CommandOutput {
    static func jsonNumber(_ value: Double) -> Any { value.isFinite ? value : NSNull() }

    static func jsonString(_ value: Any) -> String {
        let wrapped: Any = (value is [Any] || value is [String: Any]) ? value : ["value": value]
        guard JSONSerialization.isValidJSONObject(wrapped),
              let data = try? JSONSerialization.data(withJSONObject: wrapped, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8)
        else { return #"{"error": "The result could not be encoded as JSON."}"# }
        return text
    }

    static func modeJSON(_ mode: DisplayMode) -> [String: Any] {
        ["width": mode.width, "height": mode.height, "pixelWidth": mode.pixelWidth, "pixelHeight": mode.pixelHeight,
         "refreshRate": jsonNumber(mode.refreshRate), "hiDPI": mode.isHiDPI, "label": Format.mode(mode)]
    }

    static func specJSON(_ spec: DisplayModeSpec) -> [String: Any] {
        ["width": spec.width, "height": spec.height, "hiDPI": spec.hiDPI,
         "refreshRate": spec.refreshRate.map { jsonNumber($0) } ?? NSNull(), "label": spec.label]
    }

    /// The mode the user sees on a display (the HiDPI helper's mode while HiDPI mirroring is active).
    static func visibleMode(_ info: DisplayInfo) -> DisplayMode? {
        let state = AppState.shared
        if let helper = state.hiDPIMirrors[info.id] { return Services.display.currentMode(for: helper) }
        return Services.display.currentMode(for: info.id) ?? info.currentMode
    }

    /// The mode change of `info` waiting for confirmation, if any.
    static func pendingChange(_ info: DisplayInfo) -> PendingModeChange? {
        let state = AppState.shared
        return state.pendingModeChanges[state.modeTarget(for: info.id)] ?? state.pendingModeChanges[info.id]
    }

    /// Displays mirroring `info` (excluding its own HiDPI relationship).
    private static func mirrors(of info: DisplayInfo) -> [DisplayInfo] {
        let state = AppState.shared
        let member = Displays.arrangementMember(for: info.id)
        return state.displays.filter { $0.id != info.id && $0.mirrorMaster == member && !Displays.isHelper($0.id) }
    }

    struct BrightnessStatus {
        let backend: BrightnessBackend
        let brightness: Double?
        let isPending: Bool
        /// Text for `ekran get brightness`.
        let getText: String
        /// Fragment for `ekran list` (`describe(_:)`).
        let listText: String

        var jsonBrightness: Any {
            brightness.map { CommandOutput.jsonNumber(Format.percentNumber($0)) } ?? NSNull()
        }
    }

    /// Resolves a display's brightness status consistently across `ekran get brightness`, `ekran list` and `--json`.
    static func brightnessStatus(for id: DisplayID) -> BrightnessStatus {
        // Resolve any newly tracked display first so backend(for:) and control(id) do not return stale .none.
        let canControl = Displays.canControlBrightness(id)
        let backend = Services.brightness.backend(for: id)
        let control = AppState.shared.control(id)
        if backend == .none {
            guard canControl else {
                return BrightnessStatus(
                    backend: backend,
                    brightness: nil,
                    isPending: false,
                    getText: "unavailable",
                    listText: "brightness unavailable"
                )
            }
            if let queued = control.pendingBrightness {
                return BrightnessStatus(
                    backend: backend,
                    brightness: queued,
                    isPending: true,
                    getText: "\(Format.percent(queued)) (pending — Ekran is still detecting how to control it)",
                    listText: "brightness \(Format.percent(queued)) (pending, control being detected)"
                )
            }
            return BrightnessStatus(
                backend: backend,
                brightness: nil,
                isPending: true,
                getText: "not known yet (Ekran is still detecting how to control it; it can be set already)",
                listText: "brightness control being detected"
            )
        }
        if let queued = control.pendingBrightness {
            return BrightnessStatus(
                backend: backend,
                brightness: queued,
                isPending: true,
                getText: "\(Format.percent(queued)) (pending — \(backend.label))",
                listText: "brightness \(Format.percent(queued)) (\(backend.label), pending)"
            )
        }
        if (backend == .ddc || backend == .native), control.hardwareBrightness == nil {
            let pending = control.isPending
            let status = pending ? "not known yet" : "unknown"
            return BrightnessStatus(
                backend: backend,
                brightness: nil,
                isPending: pending,
                getText: "\(status) (\(backend.label))",
                listText: "brightness \(status) (\(backend.label))"
            )
        }
        let value = Services.brightness.brightness(for: id)
        return BrightnessStatus(
            backend: backend,
            brightness: value,
            isPending: false,
            getText: Format.percent(value),
            listText: "brightness \(Format.percent(value)) (\(backend.label))"
        )
    }

    /// "[id] Name (kind) — 2560×1440 @ 60 Hz HiDPI, brightness 40% (Hardware (DDC)), main, mirrors X" + details line.
    static func describe(_ info: DisplayInfo) -> String {
        let state = AppState.shared
        let name = Displays.name(info)
        let helper = state.hiDPIMirrors[info.id]
        var details: [String] = []
        if let mode = visibleMode(info) {
            details.append(Format.mode(mode) + (helper != nil ? " (HiDPI mirroring)" : ""))
        } else {
            details.append("resolution unknown")
        }
        details.append(brightnessStatus(for: info.id).listText)
        if state.isEffectivelyMain(info) { details.append("main") }
        if Displays.isRegularMirror(info), let master = info.mirrorMaster {
            details.append("mirrors \(Displays.name(Displays.physical(for: master)))")
        }
        let mirroredBy = mirrors(of: info)
        if !mirroredBy.isEmpty { details.append("mirrored by \(Format.list(mirroredBy.map { Displays.name($0) }))") }

        let control = state.control(info.id)
        var extra: [String] = ["key \(info.key.rawValue)"]
        if name != info.name { extra.append("system name “\(info.name)”") }
        if let contrast = control.contrast { extra.append("contrast \(Format.percent(contrast))") }
        if let volume = control.volume { extra.append("volume \(Format.percent(volume))\(control.isMuted == true ? " (muted)" : "")") }
        if info.supportsHDR { extra.append("HDR \(Format.onOff(info.isHDREnabled))") }
        let boost = Services.color.xdrBoost(for: info.id)
        if boost > 1.01 { extra.append("XDR \(Format.boost(boost))") }
        if info.rotation != 0 { extra.append("rotated \(info.rotation)°") }
        if Services.color.isBlackedOut(info.id) { extra.append("blacked out") }
        if state.session(forSource: info.id) != nil { extra.append("in Picture in Picture/stream") }
        if let pending = pendingChange(info) {
            let seconds = max(0, Int(pending.deadline.timeIntervalSinceNow.rounded()))
            extra.append("\(pending.applied.label) waiting for confirmation (\(seconds) s left)")
        }
        if info.isAsleep { extra.append("asleep") }
        return "[\(info.id)] \(name) (\(info.kind.label)) — \(details.joined(separator: ", "))\n    \(extra.joined(separator: ", "))"
    }

    static func json(_ info: DisplayInfo, maxXDR: Double) -> [String: Any] {
        let state = AppState.shared
        let brightness = brightnessStatus(for: info.id)
        let control = state.control(info.id)
        var d: [String: Any] = [
            "id": Int(info.id),
            "key": info.key.rawValue,
            "name": Displays.name(info),
            "systemName": info.name,
            "kind": info.kind.rawValue,
            "main": state.isEffectivelyMain(info),
            "rotation": info.rotation,
            "origin": ["x": jsonNumber(Double(info.bounds.minX)), "y": jsonNumber(Double(info.bounds.minY))],
            "hdrSupported": info.supportsHDR,
            "hdrEnabled": info.isHDREnabled,
            "hiDPIMirroring": state.hiDPIMirrors[info.id] != nil,
            "blackedOut": Services.color.isBlackedOut(info.id),
            "asleep": info.isAsleep,
            "brightnessBackend": brightness.backend.rawValue,
            "brightnessPending": brightness.isPending,
            "brightness": brightness.jsonBrightness,
            "contrast": control.contrast.map { jsonNumber(Format.percentNumber($0)) } ?? NSNull(),
            "volume": control.volume.map { jsonNumber(Format.percentNumber($0)) } ?? NSNull(),
            "muted": control.isMuted.map { $0 as Any } ?? NSNull(),
            "xdrBoost": jsonNumber(Services.color.xdrBoost(for: info.id)),
            "maxXDRBoost": jsonNumber(maxXDR),
            "vendorID": Int(info.vendorID),
            "productID": Int(info.productID),
        ]
        d["mode"] = visibleMode(info).map { modeJSON($0) as Any } ?? NSNull()
        d["pendingMode"] = pendingChange(info).map { pendingJSON($0) as Any } ?? NSNull()
        if Displays.isRegularMirror(info), let master = info.mirrorMaster {
            d["mirrorOf"] = Int(Displays.physical(for: master))
        } else {
            d["mirrorOf"] = NSNull()
        }
        d["mirroredBy"] = mirrors(of: info).map { Int($0.id) }
        if let transport = info.transport { d["transport"] = transport }
        return d
    }

    static func pendingJSON(_ pending: PendingModeChange) -> [String: Any] {
        ["applied": specJSON(pending.applied), "previous": pending.previous.map { specJSON($0) as Any } ?? NSNull(),
         "revertsAt": Format.isoFormatter.string(from: pending.deadline)]
    }

    static func describe(virtual config: VirtualScreenConfig) -> String {
        let connected = Services.virtualScreens.isConnected(config.id)
        var parts = ["\(config.aspectLabel)", "up to \(config.maxWidth)×\(config.maxHeight)"]
        if config.hiDPI { parts.append("HiDPI") }
        parts.append("\(Int(config.refreshRate.rounded())) Hz")
        var status = connected ? "connected" : "disconnected"
        if connected, let id = Services.virtualScreens.displayID(for: config.id) { status += " (display ID \(id))" }
        return "  • \(config.name) — \(parts.joined(separator: ", ")) — \(status)\n    id \(config.id.uuidString)"
    }

    static func json(virtual config: VirtualScreenConfig) -> [String: Any] {
        let connected = Services.virtualScreens.isConnected(config.id)
        var d: [String: Any] = [
            "id": config.id.uuidString, "name": config.name, "connected": connected,
            "aspect": config.aspectLabel, "maxWidth": config.maxWidth, "maxHeight": config.maxHeight,
            "hiDPI": config.hiDPI, "refreshRate": jsonNumber(config.refreshRate),
        ]
        d["displayID"] = Services.virtualScreens.displayID(for: config.id).map { Int($0) as Any } ?? NSNull()
        return d
    }

    static func describe(disconnected d: DisconnectedDisplay) -> String {
        "  • [\(d.id)] \(d.name) — disconnected \(Format.dateFormatter.string(from: d.disconnectedAt)); reconnect with: ekran connect --display=\(d.id)"
    }

    static func json(disconnected d: DisconnectedDisplay) -> [String: Any] {
        ["id": Int(d.id), "key": d.key.rawValue, "name": d.name, "disconnectedAt": Format.isoFormatter.string(from: d.disconnectedAt)]
    }

    static func parts(of preset: ConfigurationPreset) -> [String] {
        var parts: [String] = []
        if preset.includesModes { parts.append("modes") }
        if preset.includesArrangement { parts.append("arrangement") }
        if preset.includesBrightness { parts.append("brightness") }
        if preset.includesColor { parts.append("color") }
        if preset.includesConnections { parts.append("connections") }
        return parts
    }

    static func describe(preset: ConfigurationPreset) -> String {
        let count = preset.displays.count
        let parts = parts(of: preset)
        return "  • \(preset.name) — \(count) display\(count == 1 ? "" : "s"); applies \(parts.isEmpty ? "nothing" : parts.joined(separator: ", ")) — saved \(Format.dateFormatter.string(from: preset.createdAt))\n    id \(preset.id.uuidString)"
    }

    static func json(preset: ConfigurationPreset) -> [String: Any] {
        ["id": preset.id.uuidString, "name": preset.name, "displays": preset.displays.count,
         "createdAt": Format.isoFormatter.string(from: preset.createdAt), "includes": parts(of: preset),
         "mainDisplay": preset.mainDisplay.map { $0.rawValue as Any } ?? NSNull()]
    }

    // MARK: Color

    static func describe(adjustment a: ColorAdjustment) -> String {
        if a.isIdentity { return "neutral (no adjustments)" }
        var parts: [String] = []
        if abs(a.gamma - 1) >= 0.001 { parts.append("gamma \(String(format: "%.2f", a.gamma))") }
        if abs(a.contrast - 1) >= 0.001 { parts.append("contrast \(String(format: "%.2f", a.contrast))") }
        if abs(a.temperature - 6500) >= 1 { parts.append("temperature \(Int(a.temperature.rounded())) K") }
        if abs(a.redGain - 1) >= 0.001 { parts.append("red \(Format.percent(a.redGain))") }
        if abs(a.greenGain - 1) >= 0.001 { parts.append("green \(Format.percent(a.greenGain))") }
        if abs(a.blueGain - 1) >= 0.001 { parts.append("blue \(Format.percent(a.blueGain))") }
        if a.blackLevel >= 0.001 { parts.append("black level \(Format.percent(a.blackLevel))") }
        if a.invert { parts.append("inverted") }
        return parts.joined(separator: ", ")
    }

    static func json(adjustment a: ColorAdjustment) -> [String: Any] {
        ["gamma": jsonNumber(a.gamma), "contrast": jsonNumber(a.contrast), "temperature": jsonNumber(a.temperature),
         "red": jsonNumber(Format.percentNumber(a.redGain)), "green": jsonNumber(Format.percentNumber(a.greenGain)),
         "blue": jsonNumber(Format.percentNumber(a.blueGain)), "black": jsonNumber(Format.percentNumber(a.blackLevel)),
         "invert": a.invert, "neutral": a.isIdentity]
    }

    static func json(profile: ColorProfileInfo) -> [String: Any] {
        ["name": profile.name, "path": profile.path, "colorSpace": profile.colorSpace.map { $0 as Any } ?? NSNull(),
         "system": profile.isSystem]
    }

    // MARK: Picture in Picture

    static func sourceName(_ session: StreamSessionInfo) -> String {
        if let title = session.sourceTitle, session.isWindowSession { return "window “\(title)”" }
        return Displays.name(Displays.physical(for: session.sourceDisplayID))
    }

    static func describe(session: StreamSessionInfo) -> String {
        var text = session.isPIP ? "Picture in Picture of \(sourceName(session))"
                                 : "Stream of \(sourceName(session)) onto \(session.targetDisplayID.map { Displays.name($0) } ?? "?")"
        var details: [String] = []
        if let fps = session.measuredFPS, fps > 0 { details.append("\(Int(fps.rounded())) fps") }
        if !session.options.crop.isFull { details.append("cropped") }
        if session.options.rotation != 0 { details.append("rotated \(session.options.rotation)°") }
        if session.options.flipHorizontal || session.options.flipVertical { details.append("flipped") }
        if !session.isLive {
            details.append(session.error.map { "stopped: \($0)" } ?? "stopped")
        } else if !session.isRunning {
            details.append("starting")
        }
        if !details.isEmpty { text += " (\(details.joined(separator: ", ")))" }
        return "  • \(text)\n    id \(session.id.uuidString)"
    }

    static func json(session: StreamSessionInfo) -> [String: Any] {
        let crop = session.options.crop
        var d: [String: Any] = [
            "id": session.id.uuidString,
            "kind": session.isPIP ? "pip" : "stream",
            "sourceDisplayID": Int(Displays.physical(for: session.sourceDisplayID)),
            "running": session.isRunning,
            // Starting, running or restarting (what Ekran's toggles and duplicate checks count as "has a PIP").
            "live": session.isLive,
            "fps": session.options.frameRate,
            "opacity": jsonNumber(session.options.opacity),
            "rotation": session.options.rotation,
            "flipHorizontal": session.options.flipHorizontal,
            "flipVertical": session.options.flipVertical,
            "clickThrough": session.options.clickThrough,
            "crop": ["x": jsonNumber(crop.x), "y": jsonNumber(crop.y), "width": jsonNumber(crop.width), "height": jsonNumber(crop.height)],
        ]
        d["targetDisplayID"] = session.targetDisplayID.map { Int($0) as Any } ?? NSNull()
        d["windowID"] = session.sourceWindowID.map { Int($0) as Any } ?? NSNull()
        d["windowTitle"] = session.sourceTitle.map { $0 as Any } ?? NSNull()
        d["measuredFPS"] = session.measuredFPS.map { jsonNumber($0) } ?? NSNull()
        d["error"] = session.error.map { $0 as Any } ?? NSNull()
        return d
    }

    static func describe(window: CapturableWindowInfo) -> String {
        "  • [\(window.windowID)] \(window.displayName) — \(Int(window.frame.width))×\(Int(window.frame.height))"
    }

    static func json(window: CapturableWindowInfo) -> [String: Any] {
        ["id": Int(window.windowID), "title": window.title, "app": window.appName,
         "bundleID": window.bundleID.map { $0 as Any } ?? NSNull(),
         "frame": ["x": jsonNumber(Double(window.frame.minX)), "y": jsonNumber(Double(window.frame.minY)),
                   "width": jsonNumber(Double(window.frame.width)), "height": jsonNumber(Double(window.frame.height))]]
    }

    // MARK: Sidecar

    static func json(sidecar device: SidecarDeviceInfo) -> [String: Any] {
        ["id": device.id, "name": device.name, "model": device.model.map { $0 as Any } ?? NSNull(), "connected": device.isConnected]
    }
}

extension String {
    /// Indents every line by `spaces`.
    func indented(_ spaces: Int = 4) -> String {
        let pad = String(repeating: " ", count: spaces)
        return split(separator: "\n", omittingEmptySubsequences: false).map { pad + $0 }.joined(separator: "\n")
    }
}

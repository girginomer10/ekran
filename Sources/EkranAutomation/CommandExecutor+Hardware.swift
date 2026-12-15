import Foundation
import EkranCore

// MARK: - color / profile / colors / ddc

extension CommandExecutor {
    // MARK: color

    struct ColorChange {
        var reset = false
        var gamma: Double?
        var contrast: Double?
        var red: Double?
        var green: Double?
        var blue: Double?
        var temperature: Double?
        var black: Double?
        var invert: Bool?

        var isEmpty: Bool {
            !reset && gamma == nil && contrast == nil && red == nil && green == nil && blue == nil && temperature == nil
                && black == nil && invert == nil
        }

        func applied(to current: ColorAdjustment) -> ColorAdjustment {
            var adjustment = reset ? ColorAdjustment.identity : current
            if let gamma { adjustment.gamma = gamma }
            if let contrast { adjustment.contrast = contrast }
            if let red { adjustment.redGain = red }
            if let green { adjustment.greenGain = green }
            if let blue { adjustment.blueGain = blue }
            if let temperature { adjustment.temperature = temperature }
            if let black { adjustment.blackLevel = black }
            if let invert { adjustment.invert = invert }
            return adjustment
        }
    }

    static func parseColorChange(_ context: Context) throws -> ColorChange {
        var change = ColorChange()
        change.reset = context.flag("reset")
        if let raw = context.option("gamma") { change.gamma = try CommandValues.decimal("gamma", raw, in: 0.3...3.0) }
        if let raw = context.option("contrast") { change.contrast = try CommandValues.decimal("contrast", raw, in: 0.5...1.5) }
        if let raw = context.option("red") { change.red = try CommandValues.percent("red", raw, in: 0...100) }
        if let raw = context.option("green") { change.green = try CommandValues.percent("green", raw, in: 0...100) }
        if let raw = context.option("blue") { change.blue = try CommandValues.percent("blue", raw, in: 0...100) }
        if let raw = context.option("temperature") { change.temperature = try CommandValues.kelvin(raw) }
        if let raw = context.option("black") { change.black = try CommandValues.percent("black", raw, in: 0...30) }
        if let raw = context.option("invert") { change.invert = try CommandValues.bool("invert", raw) }
        return change
    }

    func color(_ context: Context) throws -> CommandResult {
        let selector = try Self.requireDisplay(context)
        let change = try Self.parseColorChange(context)

        let targets = try DisplaySelector.online(selector, allowAll: true)
        let single = selector.trimmed.lowercased() != "all"
        var lines: [String] = []
        var errors: [String] = []
        var items: [[String: Any]] = []
        for info in targets {
            let name = Displays.name(info)
            let supported = Services.color.supportsGamma(info.id)
            var item = header(info)
            if change.isEmpty {
                let current = Services.color.adjustment(for: info.id)
                let text = supported ? CommandOutput.describe(adjustment: current) : "unsupported (no gamma tables)"
                lines.append(single ? text : "[\(info.id)] \(name): \(text)")
                item["color"] = CommandOutput.json(adjustment: current)
                item["supported"] = supported
                items.append(item)
                continue
            }
            guard supported else {
                errors.append("\(name) does not support color adjustments: it has no gamma tables (virtual, AirPlay and Sidecar displays).")
                continue
            }
            let updated = change.applied(to: Services.color.adjustment(for: info.id))
            // The color service applies and saves the adjustment.
            Services.color.setAdjustment(updated, for: info.id)
            lines.append("Color of \(name): \(CommandOutput.describe(adjustment: updated))")
            item["color"] = CommandOutput.json(adjustment: updated)
            items.append(item)
        }
        if change.isEmpty {
            return CommandResult(text: lines.joined(separator: "\n"), json: single ? items[0] : items)
        }
        return CommandResult(text: lines.joined(separator: "\n"), json: ["ok": errors.isEmpty, "results": items, "errors": errors],
                             errors: errors)
    }

    // MARK: profile

    func profile(_ context: Context) throws -> CommandResult {
        let installed = Self.installedProfiles()
        if context.subcommand == "list" { return try listProfiles(context, installed) }

        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)
        let profile = try selectedProfile(context, in: installed)
        if let profile, ProfilePaths.same(Services.color.currentProfile(for: info.id)?.path, profile.path) {
            var item = header(info)
            item["profile"] = CommandOutput.json(profile: profile)
            return CommandResult(text: "\(name) already uses the color profile “\(profile.name)”.", json: item)
        }
        try Services.color.setProfile(profile, for: info.id)
        var item = header(info)
        if let profile {
            item["profile"] = CommandOutput.json(profile: profile)
            return CommandResult(text: "Color profile of \(name) set to “\(profile.name)”.", json: item)
        }
        item["profile"] = Services.color.currentProfile(for: info.id).map { CommandOutput.json(profile: $0) as Any } ?? NSNull()
        return CommandResult(text: "Color profile of \(name) restored to the factory profile.", json: item)
    }

    private func listProfiles(_ context: Context, _ installed: [ColorProfileInfo]) throws -> CommandResult {
        let targets = try context.option("display").map { [try DisplaySelector.single($0)] } ?? Displays.userDisplays
        var usage: [String: [DisplayInfo]] = [:]
        var profiles = installed
        for info in targets {
            guard let current = Services.color.currentProfile(for: info.id) else { continue }
            let normalized = ProfilePaths.normalize(current.path)
            usage[normalized, default: []].append(info)
            // A display's own profile may live outside the standard folders.
            if !profiles.contains(where: { ProfilePaths.normalize($0.path) == normalized }) { profiles.insert(current, at: 0) }
        }
        guard !profiles.isEmpty else { return CommandResult(text: "No color profiles were found.", json: ["profiles": [Any]()]) }

        let heading: String
        if context.option("display") != nil, let info = targets.first {
            heading = "Color profiles (* = used by \(Displays.name(info))):"
        } else {
            heading = "Color profiles (* = in use):"
        }
        var lines = [heading]
        var items: [[String: Any]] = []
        for profile in profiles {
            let users = usage[ProfilePaths.normalize(profile.path)] ?? []
            var line = "  \(users.isEmpty ? " " : "*") \(profile.name) — \(profile.path)"
            if !users.isEmpty && context.option("display") == nil { line += " (\(Format.list(users.map { Displays.name($0) })))" }
            lines.append(line)
            var item = CommandOutput.json(profile: profile)
            item["usedBy"] = users.map { Int($0.id) }
            items.append(item)
        }
        return CommandResult(text: lines.joined(separator: "\n"), json: ["profiles": items])
    }

    /// Installed color profiles, sorted by name.
    static func installedProfiles() -> [ColorProfileInfo] {
        Services.color.availableProfiles().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    enum ProfileSelection {
        case factory
        case path(String)
        case name(String)
    }

    /// Pure syntax validation of `profile set`'s source options (--name, --path or --factory), shared with `prepare`.
    static func parseProfileSelection(_ context: Context) throws -> ProfileSelection {
        let factory = context.flag("factory")
        let choices = (context.option("name") != nil ? 1 : 0) + (context.option("path") != nil ? 1 : 0) + (factory ? 1 : 0)
        guard choices == 1 else {
            throw EkranError("Choose exactly one of --name, --path or --factory.\nUsage: \(context.usage)")
        }
        if factory { return .factory }
        if let raw = context.option("path") {
            let path = NSString(string: raw.trimmed).expandingTildeInPath
            guard path.hasPrefix("/") else {
                throw EkranError("--path must be an absolute path (or start with ~), e.g. --path=~/Library/ColorSync/Profiles/Custom.icc.")
            }
            guard ["icc", "icm"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) else {
                throw EkranError("\(path) is not an ICC profile (.icc or .icm).")
            }
            return .path(path)
        }
        return .name(context.option("name") ?? "")
    }

    /// The profile `profile set` applies (nil = the factory profile, --factory).
    func selectedProfile(_ context: Context, in installed: [ColorProfileInfo]) throws -> ColorProfileInfo? {
        switch try Self.parseProfileSelection(context) {
        case .factory: return nil
        case .path(let path): return try profileFile(atPath: path)
        case .name(let name): return try installedProfile(named: name, in: installed)
        }
    }

    /// An ICC profile file at an already-validated absolute `.icc`/`.icm` path.
    private func profileFile(atPath path: String) throws -> ColorProfileInfo {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw EkranError("No profile file exists at \(path).")
        }
        guard let profile = ProfilePaths.profile(atPath: path) else { throw EkranError("No profile file exists at \(path).") }
        return profile
    }

    /// An installed profile by name: exact (case-insensitive) first, then part of the name.
    private func installedProfile(named raw: String, in installed: [ColorProfileInfo]) throws -> ColorProfileInfo {
        let text = raw.trimmed
        let exact = installed.filter { $0.name.caseInsensitiveCompare(text) == .orderedSame }
        let matches = exact.isEmpty
            ? installed.filter { $0.name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            : exact
        if matches.count == 1 { return matches[0] }
        if matches.isEmpty {
            throw EkranError("No installed color profile matches “\(text)”. Run 'ekran profile list', or give a file with --path.")
        }
        let listed = matches.prefix(6).map { "\($0.name) (\($0.path))" }.joined(separator: ", ")
        throw EkranError("“\(text)” matches several color profiles: \(listed)\(matches.count > 6 ? ", …" : ""). Use --path to choose one.")
    }

    // MARK: colors

    func colors(_ context: Context) throws -> CommandResult {
        Services.color.restoreSystemColors()
        return CommandResult(text: "System colors restored (gamma tables and overlays reset).", json: ["restored": true])
    }

    // MARK: ddc

    /// Writes that need --force, and why.
    private static let forceReasons: [UInt8: String] = [
        0x04: "restores the monitor's factory defaults (all of its settings are reset)",
        0x05: "restores the monitor's factory brightness and contrast",
        0x08: "restores the monitor's factory colors",
        0x60: "switches the monitor's input, so this Mac's picture may disappear from it",
        0xD6: "changes the monitor's power mode, so it may turn off and stop answering",
    ]

    /// Codes whose new value Ekran shows (brightness, contrast, volume, mute): re-read after a raw write.
    private static let refreshedCodes: Set<UInt8> = [0x10, 0x12, 0x62, 0x8D]

    /// Longest wait for a VCP read or write (a transfer normally takes well under a second; the DDC service gives up
    /// on an unresponsive channel after about 10 seconds).
    private static let transferTimeout: TimeInterval = 12
    /// Longest wait for a capabilities string (it arrives in many small fragments; slow monitors need several seconds).
    private static let capabilitiesTimeout: TimeInterval = 15

    /// DDC commands answer from the DDC service's completions (main thread), never by waiting on the main thread.
    func ddc(_ context: Context, _ reply: CommandReply) throws {
        switch context.subcommand {
        case "get": try ddcGet(context, reply)
        case "set": try ddcSet(context, reply)
        default: try ddcCapabilities(context, reply)
        }
    }

    /// "0x10 (Brightness)" for known codes, "0xE2" otherwise.
    static func label(_ code: VCPCode) -> String {
        VCPCode.known.contains(code) ? code.description : String(format: "0x%02X", code.rawValue)
    }

    private func codeJSON(_ code: VCPCode) -> [String: Any] {
        ["code": Int(code.rawValue), "hex": String(format: "0x%02X", code.rawValue),
         "codeName": VCPCode.known.contains(code) ? code.name as Any : NSNull()]
    }

    static func parseDDCGet(_ context: Context) throws -> VCPCode {
        try CommandValues.vcpCode(try requireOption(context, "code"))
    }

    static func parseDDCSet(_ context: Context) throws -> (code: VCPCode, value: UInt16) {
        let code = try CommandValues.vcpCode(try requireOption(context, "code"))
        let value = try CommandValues.vcpValue(try requireOption(context, "value"))
        if let reason = Self.forceReasons[code.rawValue], !context.flag("force") {
            throw EkranError("Writing \(Self.label(code)) \(reason). Add --force to do it anyway.")
        }
        return (code, value)
    }

    private func ddcGet(_ context: Context, _ reply: CommandReply) throws {
        let code = try Self.parseDDCGet(context)
        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)
        let label = Self.label(code)
        try Displays.requireDDC(info.id, "its VCP codes can't be read")
        reply.timeout(after: Self.transferTimeout) {
            .failure(EkranError("Reading \(label) from \(name) did not finish within \(Int(Self.transferTimeout)) seconds. Try again in a moment."))
        }
        Services.ddc.read(code, for: info.id) { [self] result in
            switch result {
            case .success(let value):
                var meaning = ""
                if code == .inputSource {
                    meaning = " = \(InputNames.name(for: value.current & 0xFF, key: info.key))"
                } else if code == .powerMode, let mode = DDCPowerMode(rawValue: value.current) {
                    meaning = " = \(mode.name)"
                }
                var item = header(info)
                codeJSON(code).forEach { item[$0.key] = $0.value }
                item["current"] = Int(value.current)
                item["max"] = Int(value.max)
                let text = "\(label) of \(name): \(value.current) (\(String(format: "0x%02X", value.current)))\(meaning), maximum \(value.max)"
                reply.succeed(CommandResult(text: text, json: item))
            case .failure(let error):
                reply.fail(EkranError("Could not read \(label) from \(name): \(message(error))"))
            }
        }
    }

    private func ddcSet(_ context: Context, _ reply: CommandReply) throws {
        let (code, value) = try Self.parseDDCSet(context)
        let label = Self.label(code)
        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)
        let id = info.id
        try Displays.requireDDC(id, "its VCP codes can't be written")
        reply.timeout(after: Self.transferTimeout) {
            .failure(EkranError("Writing \(label) to \(name) did not finish within \(Int(Self.transferTimeout)) seconds. It may still be applied; check with: ekran ddc get --display=\(id) --code=\(String(format: "0x%02X", code.rawValue))"))
        }
        Services.ddc.write(code, value: value, for: id) { [self] result in
            if case .failure(let error) = result {
                let problem = "Could not write \(label) to \(name): \(message(error))"
                if reply.isAnswered { Log.info(automationLog, "\(problem) (after the command timed out)") }
                reply.fail(EkranError(problem))
                return
            }
            // Also after a timeout: the value did change, so Ekran's own controls catch up.
            Log.info(automationLog, "Wrote \(value) to \(label) of \(name) (command)")
            if Self.refreshedCodes.contains(code.rawValue) { Services.brightness.refresh(id) }
            var item = header(info)
            codeJSON(code).forEach { item[$0.key] = $0.value }
            item["value"] = Int(value)
            reply.succeed(CommandResult(text: "Wrote \(value) (\(String(format: "0x%02X", value))) to \(label) of \(name).", json: item))
        }
    }

    /// The DDC service caches each monitor's capabilities string and joins concurrent reads, so running the command
    /// again after a timeout picks up the read that is still in progress instead of starting another one.
    private func ddcCapabilities(_ context: Context, _ reply: CommandReply) throws {
        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)
        try Displays.requireDDC(info.id, "its capabilities can't be read")
        reply.timeout(after: Self.capabilitiesTimeout) {
            .failure(EkranError("\(name) has not sent its DDC/CI capabilities yet. Run the command again in a moment."))
        }
        Services.ddc.capabilitiesString(for: info.id) { [self] result in
            switch result {
            case .success(let text):
                reply.succeed(capabilitiesResult(text, of: info))
            case .failure(let error):
                reply.fail(EkranError("Could not read the DDC/CI capabilities of \(name): \(error.localizedDescription)"))
            }
        }
    }

    private func capabilitiesResult(_ text: String, of info: DisplayInfo) -> CommandResult {
        let codes = DDCCapabilities.vcpCodes(in: text)
        let model = DDCCapabilities.field("model", in: text)
        let version = DDCCapabilities.field("mccs_ver", in: text)
        var lines = ["DDC/CI capabilities of \(Displays.name(info))"]
        var facts: [String] = []
        if let model, !model.isEmpty { facts.append("model \(model)") }
        if let version, !version.isEmpty { facts.append("MCCS \(version)") }
        if !facts.isEmpty { lines.append("  " + facts.joined(separator: ", ")) }
        if codes.isEmpty {
            lines.append("  No VCP codes are listed.")
        } else {
            lines.append("  VCP codes:")
            for entry in codes {
                let code = VCPCode(entry.code)
                var line = "    " + Self.label(code)
                if !entry.values.isEmpty {
                    let values = entry.values.map { value -> String in
                        let hex = String(format: "0x%02X", value)
                        return code == .inputSource ? "\(hex) \(InputNames.name(for: value, key: info.key))" : hex
                    }
                    line += ": " + values.joined(separator: ", ")
                }
                lines.append(line)
            }
        }
        lines.append("  Raw: \(text)")
        var item = header(info)
        item["capabilities"] = text
        item["model"] = model.map { $0 as Any } ?? NSNull()
        item["mccsVersion"] = version.map { $0 as Any } ?? NSNull()
        item["vcp"] = codes.map { entry -> [String: Any] in
            var d = codeJSON(VCPCode(entry.code))
            d["values"] = entry.values.map { Int($0) }
            return d
        }
        return CommandResult(text: lines.joined(separator: "\n"), json: item)
    }
}

// MARK: - Capabilities string parsing

/// Reads fields of an MCCS capabilities string: "(prot(monitor)type(LCD)model(X)vcp(02 10 12 60(0F 11 12) D6(01 04))mccs_ver(2.1))".
enum DDCCapabilities {
    /// The text inside `name(…)` (nested parentheses kept), nil when the field is missing.
    static func field(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: name + "(", options: .caseInsensitive) else { return nil }
        var depth = 1
        var result = ""
        var index = start.upperBound
        while index < text.endIndex {
            let character = text[index]
            if character == "(" { depth += 1 }
            if character == ")" {
                depth -= 1
                if depth == 0 { return result.trimmed }
            }
            result.append(character)
            index = text.index(after: index)
        }
        return nil
    }

    /// VCP codes with their listed values. Codes and values are two hex digits each, with or without spaces.
    static func vcpCodes(in text: String) -> [(code: UInt8, values: [UInt16])] {
        guard let list = field("vcp", in: text) else { return [] }
        let characters = Array(list)
        func hexPair(at index: Int) -> UInt8? {
            guard index + 1 < characters.count, characters[index].isHexDigit, characters[index + 1].isHexDigit else { return nil }
            return UInt8(String(characters[index...index + 1]), radix: 16)
        }
        var codes: [(code: UInt8, values: [UInt16])] = []
        var index = 0
        while index < characters.count {
            guard let code = hexPair(at: index) else {
                index += 1
                continue
            }
            index += 2
            var values: [UInt16] = []
            var next = index
            while next < characters.count, characters[next].isWhitespace { next += 1 }
            if next < characters.count, characters[next] == "(" {
                next += 1
                var depth = 1
                while next < characters.count, depth > 0 {
                    let character = characters[next]
                    if character == "(" {
                        depth += 1
                        next += 1
                    } else if character == ")" {
                        depth -= 1
                        next += 1
                    } else if depth == 1, let value = hexPair(at: next) {
                        values.append(UInt16(value))
                        next += 2
                    } else {
                        next += 1
                    }
                }
                index = next
            }
            codes.append((code, values))
        }
        return codes
    }
}

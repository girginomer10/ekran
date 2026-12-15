import Foundation
import EkranCore

/// A link's command with everything it acts on resolved when the link was opened, plus how the prompt names it.
/// `request` is what runs after Allow: displays are named by DisplayKey (or display ID), presets and virtual screens by
/// ID, iPads and color profiles by their exact name. So it changes exactly what the prompt showed, or fails when that is
/// gone, even when the selector was relative ("mouse" = the display under the pointer when the link was opened).
struct PinnedLink {
    var request: CommandRequest
    /// Prompt lines naming what the link acts on ("Display: LG UltraFine (main display)").
    var targets: [String] = []
    /// Options the target lines already cover (not listed again with their raw values).
    var shownOptions: Set<String> = []
    /// Shown last, set apart: what the link does without a safety net.
    var warnings: [String] = []
}

extension CommandExecutor {
    /// Resolves a link's request before asking (see PinnedLink), with the same rules the command uses. Throws when it
    /// can't run as it stands (no matching display, preset, virtual screen or iPad…): reported instead of asking.
    func pinnedLink(_ request: CommandRequest) throws -> PinnedLink {
        let (spec, context) = try Self.prepare(request)
        if spec.needsServices && !Displays.servicesReady {
            throw EkranError("Ekran is still starting up. Try again in a moment.")
        }
        var pin = LinkPinner(link: PinnedLink(request: request), context: context)
        switch (context.verb, context.subcommand ?? "") {
        case ("set", _):
            try pinSet(&pin, context)
        case ("confirm", _), ("revert", _):
            if context.option("display") != nil {
                try pin.display(allowAll: true)
            } else {
                pin.pendingDisplays()
            }
        case ("toggle", _):
            try pin.display(implied: "main", allowAll: true)
        case ("connect", _), ("disconnect", _):
            _ = try requireDisplay(context)
            try pin.display(allowDisconnected: true)
        case ("reconnect", _):
            if context.option("display") != nil {
                try pin.display(allowDisconnected: true)
            } else {
                pin.disconnectedDisplays()
            }
        case ("main", _), ("rotate", _), ("mirror", _):
            _ = try requireDisplay(context)
            try pin.display()
            if context.verb == "mirror", let of = context.option("of") {
                if ["none", "off", "stop", "false"].contains(of.trimmed.lowercased()) {
                    pin.link.targets.append("Mirror of: nothing (mirroring stops)")
                    pin.link.shownOptions.insert("of")
                } else {
                    try pin.display("of", label: "Mirror of")
                }
            }
        case ("hidpi", _):
            try pin.display(implied: "main")
        case ("color", _):
            _ = try requireDisplay(context)
            try pin.display(allowAll: true)
        case ("profile", "set"):
            _ = try requireDisplay(context)
            try pin.display()
            let profile = try selectedProfile(context, in: Self.installedProfiles())
            if let profile {
                if context.option("name") != nil { pin.link.request.options["name"] = profile.name }
                pin.link.targets.append("Color profile: “\(profile.name)” (\(profile.path))")
            } else {
                pin.link.targets.append("Color profile: the display's factory profile")
            }
            pin.link.shownOptions.formUnion(["name", "path", "factory"])
        case ("profile", _):
            try pin.display()
        case ("ddc", _):
            _ = try requireDisplay(context)
            try pin.display()
            if let raw = context.option("code"), let code = try? CommandValues.vcpCode(raw) {
                pin.link.targets.append("VCP code: \(Self.label(code))")
                pin.link.shownOptions.insert("code")
            }
        case ("virtual", "connect"), ("virtual", "disconnect"), ("virtual", "toggle"), ("virtual", "delete"):
            let config = try virtualConfig(context)
            pin.item(config.id, "Virtual screen: “\(config.name)”")
        case ("preset", "apply"), ("preset", "delete"):
            let preset = try selectPreset(context, in: SettingsStore.shared.settings.presets)
            pin.item(preset.id, "Preset: “\(preset.name)”")
        case ("preset", "save"):
            switch try presetSaveTarget(context, in: SettingsStore.shared.settings.presets) {
            case .existing(let preset):
                pin.item(preset.id, "Preset: “\(preset.name)” (replaced by the current configuration)")
            case .new(let name):
                pin.name(name, "Preset: “\(name)” (new)")
            }
        case ("sidecar", "connect"), ("sidecar", "disconnect"):
            let connect = context.subcommand == "connect"
            let state = connect ? "connected" : "disconnected"
            if let device = try sidecarTarget(context, devices: Self.currentSidecarDevices(), connect: connect) {
                pin.name(device.name, "iPad: \(device.name)\(device.isConnected == connect ? " (already \(state))" : "")")
            } else {
                pin.link.targets.append("iPads: every iPad is already \(state)")
            }
        case ("pip", "start"):
            if let raw = context.option("window") {
                // Without Screen Recording permission window titles are hidden; the command asks for the permission.
                if Services.stream.hasScreenCapturePermission, context.option("display") == nil, context.option("target") == nil {
                    let window = try WindowList.find(raw, in: WindowList.capturable())
                    pin.link.request.options["window"] = String(window.windowID)
                    pin.link.targets.append("Window: “\(window.displayName)”")
                    pin.link.shownOptions.insert("window")
                }
            } else {
                try pin.display(implied: "main")
                try pin.display("target", label: "Onto display")
            }
        case ("pip", "stop"):
            try pin.display()
            try pin.display("target", label: "Onto display")
        default:
            break
        }
        return pin.link
    }

    private func pinSet(_ pin: inout LinkPinner, _ context: Context) throws {
        _ = try requireDisplay(context)
        let targets = try pin.display(allowAll: true)
        // Reference presets belong to one display; with "all" each display looks the name up itself.
        if let raw = context.option("preset"), targets.count == 1, pin.link.request.options["display"] != "all",
           let preset = try? referencePreset(raw.trimmed, for: targets[0]) {
            pin.link.request.options["preset"] = String(preset.id)
            pin.link.targets.append("Reference preset: \(preset.name)")
            pin.link.shownOptions.insert("preset")
        }
        // --keep skips the "Keep this resolution?" panel and its automatic revert, the only way back from a mode the
        // display can't show: say so when that safety net matters.
        guard context.flag("keep"), let raw = context.option("resolution"), let request = ModeTools.parseResolution(raw) else { return }
        let applied = "With “keep” it is applied permanently, without the “Keep this resolution?” panel and its automatic revert"
        for info in targets {
            let name = Displays.name(info)
            let choice = resolutionChoice(request, for: info)
            // Ekran's own virtual screens and HiDPI helpers have no signal to lose.
            guard !Displays.isOwnVirtual(info), choice.target == info.id else { continue }
            guard let mode = choice.mode else {
                pin.link.warnings.append("Warning: \(raw) can't be checked on \(name) right now. \(applied).")
                continue
            }
            let unchanged = choice.current == mode
                && AppState.shared.pendingModeChanges[choice.target] == nil
                && !AppState.shared.unconfirmedModeKeys.contains(info.key)
            guard ModeTools.isRisky(mode), !unchanged else { continue }
            pin.link.warnings.append("Warning: \(Format.mode(mode)) is a hidden or unusual mode of \(name). \(applied): if \(name) shows no picture, it stays that way.")
        }
    }
}

/// Builds a PinnedLink step by step (see CommandExecutor.pinnedLink).
private struct LinkPinner {
    var link: PinnedLink
    let context: CommandExecutor.Context

    /// Pins the display option `option`, or the display the command uses without it (`implied`), with the command's
    /// own selector rules. One display → its DisplayKey; "all" stays "all" and the prompt lists the displays it covers
    /// now. Returns the online displays it stands for.
    @discardableResult
    mutating func display(_ option: String = "display", label: String = "Display", implied: String? = nil,
                          allowAll: Bool = false, allowDisconnected: Bool = false) throws -> [DisplayInfo] {
        guard let raw = context.option(option) ?? implied else { return [] }
        link.shownOptions.insert(option)
        switch try DisplaySelector.match(raw, allowAll: allowAll) {
        case .online(let list):
            if raw.trimmed.lowercased() == "all" {
                link.request.options[option] = "all"
                link.targets.append("\(label): all displays (\(Format.list(list.map(Self.name))))")
            } else {
                link.request.options[option] = Self.selector(list[0].id, list[0].key)
                link.targets.append("\(label): \(Self.name(list[0]))")
            }
            return list
        case .disconnected(let d):
            guard allowDisconnected else {
                throw EkranError("\(d.name) is disconnected. Reconnect it with: ekran connect --display=\(d.id)")
            }
            link.request.options[option] = Self.selector(d.id, d.key)
            link.targets.append("\(label): \(d.name) (disconnected)")
            return []
        }
    }

    /// `confirm` / `revert` without --display act on every display waiting for confirmation.
    mutating func pendingDisplays() {
        let state = AppState.shared
        let infos = state.pendingModeChanges.values.sorted { $0.deadline < $1.deadline }.compactMap {
            state.display(Displays.physical(for: $0.displayID)) ?? state.display($0.displayID)
        }
        switch infos.count {
        case 0:
            link.targets.append("Display: none (no resolution is waiting for confirmation)")
        case 1:
            link.request.options["display"] = Self.selector(infos[0].id, infos[0].key)
            link.targets.append("Display: \(Self.name(infos[0]))")
            link.shownOptions.insert("display")
        default:
            link.targets.append("Displays: \(Format.list(infos.map(Self.name)))")
        }
    }

    /// `reconnect` without --display reconnects every disconnected display.
    mutating func disconnectedDisplays() {
        let names = AppState.shared.disconnectedDisplays.map(\.name)
        link.targets.append(names.isEmpty ? "Displays: none (no display is disconnected)" : "Displays: \(Format.list(names))")
    }

    /// Pins a preset or virtual screen by ID; the name (an argument or --name) is dropped.
    mutating func item(_ id: UUID, _ target: String) {
        link.request.options["id"] = id.uuidString
        link.request.options.removeValue(forKey: "name")
        link.request.positional.removeLast(context.positional.count)
        link.targets.append(target)
        link.shownOptions.insert("id")
    }

    /// Pins an exact name as --name (replacing a name given as an argument).
    mutating func name(_ name: String, _ target: String) {
        link.request.options["name"] = name
        link.request.positional.removeLast(context.positional.count)
        link.targets.append(target)
        link.shownOptions.insert("name")
    }

    static func name(_ info: DisplayInfo) -> String {
        Displays.name(info) + (Displays.state.isEffectivelyMain(info) ? " (main display)" : "")
    }

    /// The DisplayKey, which still selects the display after a reconnect; the display ID when another display (online
    /// or disconnected) has the same key, because selectors take the first display with a key.
    static func selector(_ id: DisplayID, _ key: DisplayKey) -> String {
        let state = AppState.shared
        func same(_ other: DisplayKey) -> Bool { other.rawValue.caseInsensitiveCompare(key.rawValue) == .orderedSame }
        let count = state.displays.filter { same($0.key) }.count + state.disconnectedDisplays.filter { same($0.key) }.count
        return count == 1 ? key.rawValue : String(id)
    }
}

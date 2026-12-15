import Foundation
import CoreGraphics
import EkranCore

// MARK: - virtual / preset / sidecar / pip / protection

extension CommandExecutor {
    /// The user's virtual screens (HiDPI helpers excluded), in settings order.
    func virtualConfigs() -> [VirtualScreenConfig] {
        SettingsStore.shared.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }
    }

    /// An item by name: exact (case-insensitive) first, then part of the name.
    func pick<Item>(_ raw: String, in items: [Item], name: (Item) -> String, kind: String, listCommand: String,
                    idOption: Bool) throws -> Item {
        let text = raw.trimmed
        let exact = items.filter { name($0).caseInsensitiveCompare(text) == .orderedSame }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 {
            throw EkranError("Several \(kind)s are named “\(text)”." + (idOption ? " Use --id instead (see '\(listCommand)')." : ""))
        }
        let partial = items.filter { name($0).range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        if partial.count == 1 { return partial[0] }
        if partial.isEmpty { throw EkranError("No \(kind) matches “\(text)”. Run '\(listCommand)'.") }
        let names = partial.map { "“\(name($0))”" }.joined(separator: ", ")
        throw EkranError("“\(text)” matches several \(kind)s: \(names). Use the full name\(idOption ? " or --id" : "").")
    }

    /// The name given as an argument or with --name (not both).
    static func nameArgument(_ context: Context) throws -> String? {
        if context.option("name") != nil && context.positional(0) != nil {
            throw EkranError("Give the name either as an argument or with --name, not both.\nUsage: \(context.usage)")
        }
        return context.option("name") ?? context.positional(0)
    }

    enum EntitySelector {
        case id(UUID)
        case name(String)
        case implied
    }

    /// Pure selector parsing for named/UUID items (virtual screens, presets), shared with `prepare`.
    static func parseEntitySelector(_ context: Context, kind: String, listCommand: String) throws -> EntitySelector {
        let name = try nameArgument(context)
        if let raw = context.option("id") {
            guard name == nil else { throw EkranError("Use either --id or a name, not both.\nUsage: \(context.usage)") }
            guard let uuid = UUID(uuidString: raw.trimmed) else {
                throw EkranError("--id must be the ID (UUID) of a \(kind); see '\(listCommand)'.")
            }
            return .id(uuid)
        }
        if let name {
            let trimmed = name.trimmed
            guard !trimmed.isEmpty else {
                throw EkranError("--name needs a value (e.g. --name=\(example(for: "name"))).\nUsage: \(context.usage)")
            }
            return .name(trimmed)
        }
        return .implied
    }

    // MARK: virtual

    func virtual(_ context: Context) throws -> CommandResult {
        let service: VirtualScreenServicing = Services.virtualScreens
        switch context.subcommand {
        case "create":
            return try createVirtualScreen(context)
        case "connect":
            let config = try virtualConfig(context)
            var item = CommandOutput.json(virtual: config)
            if let id = service.displayID(for: config.id), service.isConnected(config.id) {
                return CommandResult(text: "\(config.name) is already connected (display ID \(id)).", json: item)
            }
            guard service.isSupported else { throw EkranError("Virtual screens are not supported on this Mac.") }
            let id = try service.connect(config.id)
            item["connected"] = true
            item["displayID"] = Int(id)
            return CommandResult(text: "Connected the virtual screen \(config.name) (display ID \(id)).", json: item)
        case "disconnect":
            let config = try virtualConfig(context)
            guard service.isConnected(config.id) else {
                return CommandResult(text: "\(config.name) is not connected.", json: CommandOutput.json(virtual: config))
            }
            service.disconnect(config.id)
            var item = CommandOutput.json(virtual: config)
            item["connected"] = false
            return CommandResult(text: "Disconnected the virtual screen \(config.name).", json: item)
        case "toggle":
            let config = try virtualConfig(context)
            let result = try actions.toggleVirtualScreen(config.id)
            var item = CommandOutput.json(virtual: result.config)
            item["connected"] = result.connected
            let text = result.connected
                ? "Connected the virtual screen \(result.config.name)\(service.displayID(for: config.id).map { " (display ID \($0))" } ?? "")."
                : "Disconnected the virtual screen \(result.config.name)."
            return CommandResult(text: text, json: item)
        case "delete":
            let config = try virtualConfig(context)
            service.remove(config.id)
            return CommandResult(text: "Deleted the virtual screen \(config.name).", json: ["deleted": ["id": config.id.uuidString, "name": config.name]])
        default:
            let configs = virtualConfigs()
            guard !configs.isEmpty else {
                return CommandResult(text: "No virtual screens. Create one with: ekran virtual create --name=N --width=W --height=H",
                                     json: ["virtualScreens": [Any]()])
            }
            return CommandResult(text: "Virtual screens:\n" + configs.map { CommandOutput.describe(virtual: $0) }.joined(separator: "\n"),
                                 json: ["virtualScreens": configs.map { CommandOutput.json(virtual: $0) }])
        }
    }

    /// The virtual screen a command acts on: by --id, by name, or the only one.
    func virtualConfig(_ context: Context) throws -> VirtualScreenConfig {
        let configs = virtualConfigs()
        switch try Self.parseEntitySelector(context, kind: "virtual screen", listCommand: "ekran virtual list") {
        case .id(let uuid):
            guard let config = configs.first(where: { $0.id == uuid }) else {
                throw EkranError("No virtual screen has the ID \(uuid.uuidString). Run 'ekran virtual list'.")
            }
            return config
        case .name(let name):
            return try pick(name, in: configs, name: \.name, kind: "virtual screen", listCommand: "ekran virtual list", idOption: true)
        case .implied:
            guard !configs.isEmpty else {
                throw EkranError("There are no virtual screens. Create one with: ekran virtual create --name=N --width=W --height=H")
            }
            guard configs.count == 1 else {
                throw EkranError("Which virtual screen? Choose one with --name: \(configs.map { "“\($0.name)”" }.joined(separator: ", ")).\nUsage: \(context.usage)")
            }
            return configs[0]
        }
    }

    struct VirtualCreateInput {
        let name: String
        let width: Int
        let height: Int
        let refresh: Double
        let hiDPI: Bool
        let connect: Bool
    }

    /// Pure argument validation for `virtual create`, shared with `prepare`.
    static func parseVirtualCreate(_ context: Context) throws -> VirtualCreateInput {
        guard let rawName = try nameArgument(context)?.trimmed, !rawName.isEmpty else {
            throw EkranError("--name is required (e.g. --name=\"Sidecar Desk\").\nUsage: \(context.usage)")
        }
        guard rawName.count <= 64 else { throw EkranError("--name is too long (64 characters at most).") }
        let width = try CommandValues.integer("width", try requireOption(context, "width"), in: 320...8192)
        let height = try CommandValues.integer("height", try requireOption(context, "height"), in: 320...8192)
        let refresh = try context.option("refresh").map { try CommandValues.decimal("refresh", $0, in: 1...240) } ?? 60
        return VirtualCreateInput(name: rawName, width: width, height: height, refresh: refresh,
                                  hiDPI: context.flag("hidpi"), connect: context.flag("connect"))
    }

    private func createVirtualScreen(_ context: Context) throws -> CommandResult {
        let service: VirtualScreenServicing = Services.virtualScreens
        let input = try Self.parseVirtualCreate(context)
        let rawName = input.name
        guard !virtualConfigs().contains(where: { $0.name.caseInsensitiveCompare(rawName) == .orderedSame }) else {
            throw EkranError("A virtual screen named “\(rawName)” already exists. Choose another name, or delete it first.")
        }
        let width = input.width
        let height = input.height
        let refresh = input.refresh
        let hiDPI = input.hiDPI
        guard service.isSupported else { throw EkranError("Virtual screens are not supported on this Mac.") }

        var divisor = width
        var rest = height
        while rest != 0 { (divisor, rest) = (rest, divisor % rest) }
        let config = VirtualScreenConfig(name: rawName, aspectWidth: width / divisor, aspectHeight: height / divisor,
                                         maxWidth: width, maxHeight: height, defaultWidth: nil, defaultHeight: nil,
                                         hiDPI: hiDPI, refreshRate: refresh)
        let created = service.add(config)
        let resolutions = service.plannedResolutions(for: created).sorted(by: >)
        var lines = ["Created the virtual screen \(created.name): up to \(created.maxWidth)×\(created.maxHeight)\(hiDPI ? " HiDPI" : ""), \(CommandValues.number(created.refreshRate)) Hz."]
        if !resolutions.isEmpty {
            let shown = resolutions.prefix(10).map { "\($0.width)×\($0.height)" }.joined(separator: ", ")
            lines.append("Resolutions: \(shown)\(resolutions.count > 10 ? ", …" : "")")
        }
        var item = CommandOutput.json(virtual: created)
        item["resolutions"] = resolutions.map { ["width": $0.width, "height": $0.height] }
        guard input.connect else {
            lines.append("Connect it with: ekran virtual connect --id=\(created.id.uuidString)")
            return CommandResult(text: lines.joined(separator: "\n"), json: item)
        }
        do {
            let id = try service.connect(created.id)
            lines.append("Connected (display ID \(id)).")
            item["connected"] = true
            item["displayID"] = Int(id)
            return CommandResult(text: lines.joined(separator: "\n"), json: item)
        } catch {
            let problem = "\(created.name) was created but could not be connected: \(message(error))"
            return CommandResult(text: lines.joined(separator: "\n"), json: item, errors: [problem])
        }
    }

    // MARK: preset

    func preset(_ context: Context) throws -> CommandResult {
        let stored = SettingsStore.shared.settings.presets
        switch context.subcommand {
        case "apply":
            let preset = try selectPreset(context, in: stored)
            // Applied step by step with settle delays; problems are reported in the app.
            presets.apply(preset.id)
            return CommandResult(text: "Applying preset “\(preset.name)”…", json: ["applying": CommandOutput.json(preset: preset)])
        case "save":
            switch try presetSaveTarget(context, in: stored) {
            case .existing(let existing):
                guard let updated = presets.update(existing.id) else { throw EkranError("The preset “\(existing.name)” no longer exists.") }
                return CommandResult(text: "Updated preset “\(updated.name)” with the current configuration.",
                                     json: ["updated": CommandOutput.json(preset: updated)])
            case .new(let name):
                let saved = presets.save(named: name)
                return CommandResult(text: "Saved the current configuration as preset “\(saved.name)”.",
                                     json: ["saved": CommandOutput.json(preset: saved)])
            }
        case "delete":
            let preset = try selectPreset(context, in: stored)
            presets.delete(preset.id)
            return CommandResult(text: "Deleted preset “\(preset.name)”.", json: ["deleted": ["id": preset.id.uuidString, "name": preset.name]])
        default:
            guard !stored.isEmpty else {
                return CommandResult(text: "No presets. Save the current configuration with: ekran preset save --name=N", json: ["presets": [Any]()])
            }
            return CommandResult(text: "Presets:\n" + stored.map { CommandOutput.describe(preset: $0) }.joined(separator: "\n"),
                                 json: ["presets": stored.map { CommandOutput.json(preset: $0) }])
        }
    }

    enum PresetSaveTarget {
        /// Overwritten with the current configuration.
        case existing(ConfigurationPreset)
        /// A new preset with this name.
        case new(String)
    }

    enum PresetSaveSelector {
        case id(UUID)
        case name(String)
    }

    /// Pure target parsing for `preset save`, shared with `prepare`.
    static func parsePresetSave(_ context: Context) throws -> PresetSaveSelector {
        let name = try nameArgument(context)?.trimmed
        if let raw = context.option("id") {
            guard name == nil else { throw EkranError("Use either --id or --name, not both.\nUsage: \(context.usage)") }
            guard let uuid = UUID(uuidString: raw.trimmed) else {
                throw EkranError("--id must be the ID (UUID) of a preset; see 'ekran preset list'.")
            }
            return .id(uuid)
        }
        guard let name, !name.isEmpty else {
            throw EkranError("--name is required (an existing name updates that preset).\nUsage: \(context.usage)")
        }
        return .name(name)
    }

    /// What `preset save` writes: the preset given by --id or by its exact name (case-insensitive), else a new one.
    func presetSaveTarget(_ context: Context, in stored: [ConfigurationPreset]) throws -> PresetSaveTarget {
        switch try Self.parsePresetSave(context) {
        case .id(let uuid):
            guard let preset = stored.first(where: { $0.id == uuid }) else {
                throw EkranError("No preset has the ID \(uuid.uuidString). Run 'ekran preset list'.")
            }
            return .existing(preset)
        case .name(let name):
            if let existing = stored.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                return .existing(existing)
            }
            return .new(name)
        }
    }

    /// The preset a command acts on: by --id, by name, or the only one.
    func selectPreset(_ context: Context, in stored: [ConfigurationPreset]) throws -> ConfigurationPreset {
        switch try Self.parseEntitySelector(context, kind: "preset", listCommand: "ekran preset list") {
        case .id(let uuid):
            guard let preset = stored.first(where: { $0.id == uuid }) else {
                throw EkranError("No preset has the ID \(uuid.uuidString). Run 'ekran preset list'.")
            }
            return preset
        case .name(let name):
            return try pick(name, in: stored, name: \.name, kind: "preset", listCommand: "ekran preset list", idOption: true)
        case .implied:
            guard !stored.isEmpty else { throw EkranError("There are no presets. Save one with: ekran preset save --name=N") }
            guard stored.count == 1 else {
                throw EkranError("Which preset? Choose one with --name: \(stored.map { "“\($0.name)”" }.joined(separator: ", ")).\nUsage: \(context.usage)")
            }
            return stored[0]
        }
    }

    // MARK: sidecar

    private static let noSidecarDevices = "No iPad is available for Sidecar. Make sure it is nearby, unlocked, signed in to the same Apple Account, and that Wi-Fi and Bluetooth are on."
    /// Longest wait for a Sidecar connection (they usually take a few seconds).
    private static let sidecarTimeout: TimeInterval = 20

    /// The current Sidecar devices (refreshed first; on the main thread the refresh updates AppState right away).
    static func currentSidecarDevices() -> [SidecarDeviceInfo] {
        Services.display.refreshSidecarDevices()
        return AppState.shared.sidecarDevices
    }

    /// Connecting and disconnecting answer from the Sidecar completion, with a timeout; the main thread never waits.
    func sidecar(_ context: Context, _ reply: CommandReply) throws {
        let devices = Self.currentSidecarDevices()
        switch context.subcommand {
        case "connect", "disconnect":
            let connect = context.subcommand == "connect"
            guard let device = try sidecarTarget(context, devices: devices, connect: connect) else {
                reply.succeed(CommandResult(text: "Every iPad is already \(connect ? "connected" : "disconnected").",
                                            json: ["devices": devices.map { CommandOutput.json(sidecar: $0) }]))
                return
            }
            sidecarConnection(device, connect: connect, reply: reply)
        default:
            guard !devices.isEmpty else {
                reply.succeed(CommandResult(text: Self.noSidecarDevices, json: ["devices": [Any]()]))
                return
            }
            let lines = devices.map { device in
                "  • \(device.name)\(device.model.map { " (\($0))" } ?? "") — \(device.isConnected ? "connected" : "available")"
            }
            reply.succeed(CommandResult(text: "Sidecar devices:\n" + lines.joined(separator: "\n"),
                                        json: ["devices": devices.map { CommandOutput.json(sidecar: $0) }]))
        }
    }

    /// Pure name parsing for `sidecar connect|disconnect`, shared with `prepare`.
    static func parseSidecarName(_ context: Context) throws -> String? {
        guard let name = try nameArgument(context) else { return nil }
        let trimmed = name.trimmed
        guard !trimmed.isEmpty else {
            throw EkranError("--name needs a value (e.g. --name=\(example(for: "name"))).\nUsage: \(context.usage)")
        }
        return trimmed
    }

    /// The iPad `sidecar connect|disconnect` acts on: the one named, the only one, or the only one not in the wanted
    /// state yet. nil = there are several and every one is already in that state.
    func sidecarTarget(_ context: Context, devices: [SidecarDeviceInfo], connect: Bool) throws -> SidecarDeviceInfo? {
        if let name = try Self.parseSidecarName(context) {
            return try pick(name, in: devices, name: \.name, kind: "Sidecar device", listCommand: "ekran sidecar list", idOption: false)
        }
        guard !devices.isEmpty else { throw EkranError(Self.noSidecarDevices) }
        if devices.count == 1 { return devices[0] }
        let candidates = devices.filter { $0.isConnected != connect }
        if candidates.count == 1 { return candidates[0] }
        if candidates.isEmpty { return nil }
        throw EkranError("Several iPads are available: \(candidates.map { "“\($0.name)”" }.joined(separator: ", ")). Choose one with --name.\nUsage: \(context.usage)")
    }

    private func sidecarConnection(_ device: SidecarDeviceInfo, connect: Bool, reply: CommandReply) {
        let verb = connect ? "connected" : "disconnected"
        let deviceID = device.id
        func reachedState() -> Bool { AppState.shared.sidecarDevices.first { $0.id == deviceID }?.isConnected == connect }
        func done() -> CommandResult {
            var item = CommandOutput.json(sidecar: device)
            item["connected"] = connect
            return CommandResult(text: connect ? "Connected to \(device.name) with Sidecar." : "Disconnected from \(device.name).",
                                 json: item)
        }
        if device.isConnected == connect {
            reply.succeed(CommandResult(text: "\(device.name) is already \(verb).", json: CommandOutput.json(sidecar: device)))
            return
        }
        // If SidecarCore's completion is late or never comes, the device list tells whether the change happened.
        reply.timeout(after: Self.sidecarTimeout) {
            Services.display.refreshSidecarDevices()
            if reachedState() { return .success(done()) }
            return .failure(EkranError("\(device.name) did not get \(verb) within \(Int(Self.sidecarTimeout)) seconds. It may still finish; check with: ekran sidecar list"))
        }
        // Called on the main thread, possibly right away (Sidecar unavailable, device gone, already in that state).
        let completion: (Error?) -> Void = { error in
            guard !reply.isAnswered else {
                // The command timed out already: a late failure is shown in the app instead.
                if let error { AppState.shared.report(error, context: "Sidecar") }
                return
            }
            if let error { reply.fail(error) } else { reply.succeed(done()) }
        }
        if connect {
            Services.display.connectSidecar(deviceID, completion: completion)
        } else {
            Services.display.disconnectSidecar(deviceID, completion: completion)
        }
    }

    // MARK: pip

    func pip(_ context: Context) throws -> CommandResult {
        switch context.subcommand {
        case "start": return try startPIP(context)
        case "windows": return try listWindows()
        case "stop": return try stopPIP(context)
        default: return listSessions()
        }
    }

    struct PIPStartInput {
        let windowSelector: String?
        let displaySelector: String
        let targetSelector: String?
        let frameRate: Int?
        let opacity: Double?
        let rotation: Int?
        let flip: (horizontal: Bool, vertical: Bool)?
        let clickThrough: Bool?
        let crop: CommandValues.CropSpec?
    }

    /// Pure option validation for `pip start`, shared with `prepare`.
    static func parsePIPStart(_ context: Context) throws -> PIPStartInput {
        let windowSelector = context.option("window")
        if windowSelector != nil && (context.option("display") != nil || context.option("target") != nil) {
            throw EkranError("--window can't be combined with --display or --target: a window gets its own Picture in Picture window.\nUsage: \(context.usage)")
        }
        try rejectAll(context, option: "display")
        try rejectAll(context, option: "target")
        let frameRate = try context.option("fps").map { try CommandValues.integer("fps", $0, in: 1...240) }
        let opacity = try context.option("opacity").map { try CommandValues.opacity($0) }
        let rotation = try context.option("rotation").map { try CommandValues.rotation($0) }
        let flip = try context.option("flip").map { try CommandValues.flip($0) }
        let clickThrough = try context.option("click-through").map { try CommandValues.bool("click-through", $0) }
        let crop = try context.option("crop").map { try CommandValues.parseCrop($0) }
        return PIPStartInput(windowSelector: windowSelector, displaySelector: context.option("display") ?? "main",
                             targetSelector: context.option("target"), frameRate: frameRate, opacity: opacity,
                             rotation: rotation, flip: flip, clickThrough: clickThrough, crop: crop)
    }

    private func startPIP(_ context: Context) throws -> CommandResult {
        // Everything is validated before anything starts.
        let input = try Self.parsePIPStart(context)
        var options = SettingsStore.shared.settings.pip
        if let frameRate = input.frameRate { options.frameRate = frameRate }
        if let opacity = input.opacity { options.opacity = opacity }
        if let rotation = input.rotation { options.rotation = rotation }
        if let flip = input.flip {
            options.flipHorizontal = flip.horizontal
            options.flipVertical = flip.vertical
        }
        if let clickThrough = input.clickThrough { options.clickThrough = clickThrough }

        if let windowSelector = input.windowSelector {
            try requireScreenRecording()
            let window = try WindowList.find(windowSelector, in: WindowList.capturable())
            if let crop = input.crop { options.crop = try crop.resolve(sourceSize: window.frame.size) }
            guard let session = Services.stream.startWindowPIP(windowID: window.windowID, options: options) else {
                throw EkranError("Could not start Picture in Picture of “\(window.displayName)”.")
            }
            return CommandResult(text: "Starting Picture in Picture of “\(window.displayName)”…",
                                 json: ["session": session.uuidString, "window": CommandOutput.json(window: window)])
        }

        let source = try DisplaySelector.single(input.displaySelector)
        let sourceName = Displays.name(source)
        let capture = Displays.contentSource(for: source.id)
        let target = try input.targetSelector.map { try DisplaySelector.single($0) }
        if let crop = input.crop {
            options.crop = try crop.resolve(sourceSize: AppState.shared.display(capture)?.bounds.size ?? source.bounds.size)
        }
        if let target, Displays.contentSource(for: target.id) == capture {
            let what = target.id == source.id ? "itself" : "\(Displays.name(target)), which shows the same picture"
            throw EkranError("\(sourceName) can't be streamed onto \(what).")
        }
        try requireScreenRecording()
        if let target {
            guard let session = Services.stream.startStream(source: source.id, target: target.id, options: options) else {
                throw EkranError("Could not stream \(sourceName) onto \(Displays.name(target)).")
            }
            return CommandResult(text: "Streaming \(sourceName) onto \(Displays.name(target))…",
                                 json: ["session": session.uuidString, "source": header(source), "target": header(target)])
        }
        guard let session = Services.stream.startPIP(source: source.id, options: options) else {
            throw EkranError("Could not start Picture in Picture of \(sourceName).")
        }
        return CommandResult(text: "Starting Picture in Picture of \(sourceName)…", json: ["session": session.uuidString, "source": header(source)])
    }

    private func listSessions() -> CommandResult {
        let sessions = AppState.shared.streamSessions
        guard !sessions.isEmpty else {
            return CommandResult(text: "No Picture in Picture windows or streams are running.", json: ["sessions": [Any]()])
        }
        return CommandResult(text: "Picture in Picture and streams:\n" + sessions.map { CommandOutput.describe(session: $0) }.joined(separator: "\n"),
                             json: ["sessions": sessions.map { CommandOutput.json(session: $0) }])
    }

    private func listWindows() throws -> CommandResult {
        // Without Screen Recording permission the window server hides other apps' window titles.
        try requireScreenRecording()
        let windows = WindowList.capturable()
        guard !windows.isEmpty else {
            return CommandResult(text: "No window can be shown in Picture in Picture right now.", json: ["windows": [Any]()])
        }
        return CommandResult(text: "Windows (front to back):\n" + windows.map { CommandOutput.describe(window: $0) }.joined(separator: "\n"),
                             json: ["windows": windows.map { CommandOutput.json(window: $0) }])
    }

    /// Pure option validation for `pip stop`, shared with `prepare`.
    static func validatePIPStop(_ context: Context) throws {
        let filtered = context.option("display") != nil || context.option("target") != nil || context.option("window") != nil
        if context.flag("all") && filtered {
            throw EkranError("--all can't be combined with --display, --target or --window.\nUsage: \(context.usage)")
        }
        try rejectAll(context, option: "display")
        try rejectAll(context, option: "target")
    }

    private func stopPIP(_ context: Context) throws -> CommandResult {
        try Self.validatePIPStop(context)
        let filtered = context.option("display") != nil || context.option("target") != nil || context.option("window") != nil
        let sessions = AppState.shared.streamSessions
        var matches = sessions
        if let raw = context.option("display") {
            let capture = Displays.contentSource(for: try DisplaySelector.single(raw).id)
            matches = matches.filter { !$0.isWindowSession && $0.sourceDisplayID == capture }
        }
        if let raw = context.option("target") {
            let info = try DisplaySelector.single(raw)
            let ids: Set<DisplayID> = [info.id, Displays.arrangementMember(for: info.id), Displays.contentSource(for: info.id)]
            matches = matches.filter { $0.targetDisplayID.map { ids.contains($0) } ?? false }
        }
        if let raw = context.option("window") {
            let text = raw.trimmed
            if let windowID = UInt32(text) {
                matches = matches.filter { $0.sourceWindowID == windowID }
            } else {
                matches = matches.filter {
                    $0.isWindowSession && ($0.sourceTitle?.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
                }
            }
        }
        guard !sessions.isEmpty else {
            return CommandResult(text: "No Picture in Picture windows or streams are running.", json: ["stopped": [Any]()])
        }
        guard !matches.isEmpty else {
            return CommandResult(text: "No running Picture in Picture window or stream matches.", json: ["stopped": [Any]()])
        }
        if filtered {
            matches.forEach { Services.stream.stop($0.id) }
        } else {
            Services.stream.stopAll()
        }
        let lines = matches.map { $0.isPIP ? "Picture in Picture of \(CommandOutput.sourceName($0))"
                                           : "stream of \(CommandOutput.sourceName($0))" }
        return CommandResult(text: "Stopped \(Format.list(lines)).", json: ["stopped": matches.map { $0.id.uuidString }])
    }

    // MARK: protection

    func protectionCommand(_ context: Context) throws -> CommandResult {
        let current = SettingsStore.shared.settings.protection
        let parts = Self.protectedParts(current)
        switch context.subcommand {
        case "on", "off":
            let enable = context.subcommand == "on"
            let json: [String: Any] = ["enabled": enable, "protects": parts]
            if current.enabled == enable {
                return CommandResult(text: "Configuration protection is already \(enable ? "on" : "off").", json: json)
            }
            // Turning it on records the current configuration as the one to keep.
            SettingsStore.shared.update { $0.protection.enabled = enable }
            let text = enable ? "Configuration protection is on (keeps \(parts.isEmpty ? "nothing — choose what to keep in Settings" : Format.list(parts)))."
                              : "Configuration protection is off."
            return CommandResult(text: text, json: json)
        default:
            let what = parts.isEmpty ? "nothing is selected" : "keeps \(Format.list(parts))"
            return CommandResult(text: "Configuration protection is \(current.enabled ? "on" : "off") (\(what)).",
                                 json: ["enabled": current.enabled, "protects": parts])
        }
    }

    private static func protectedParts(_ settings: ProtectionSettings) -> [String] {
        var parts: [String] = []
        if settings.protectMode { parts.append("resolution") }
        if settings.protectRotation { parts.append("rotation") }
        if settings.protectMainDisplay { parts.append("main display") }
        if settings.protectArrangement { parts.append("arrangement") }
        if settings.protectMirroring { parts.append("mirroring") }
        if settings.protectColorProfile { parts.append("color profile") }
        if settings.protectHDR { parts.append("HDR") }
        return parts
    }
}

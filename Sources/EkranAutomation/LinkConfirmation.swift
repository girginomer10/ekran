import AppKit
import EkranCore

/// ekran:// links can be opened by any web page or app, so a link that changes something only runs after the user
/// allowed it (unless GeneralSettings.allowURLCommandsWithoutConfirmation). Read-only and UI verbs run directly.
/// The CLI is a different, authenticated channel and is never prompted. Main thread only.
///
/// The prompt shows a PinnedLink: what the link acts on was resolved when it was opened, and exactly that runs after
/// Allow. One prompt at a time; the next one only after the allowed command has answered.
final class LinkConfirmation {
    /// Verbs a link may run without asking: they only show something or read state.
    static let unpromptedVerbs: Set<String> = ["menu", "settings", "help", "version", "list", "get", "identify"]
    /// Links waiting while a prompt is open (more are dropped: a page must not be able to queue up prompts).
    private static let maxQueued = 3

    private struct PendingLink {
        let link: PinnedLink
        let url: String
        /// Runs the allowed request and calls its second argument once the command has answered.
        let run: (CommandRequest, @escaping () -> Void) -> Void
    }

    private var queue: [PendingLink] = []
    private var isBusy = false

    static func needsConfirmation(_ request: CommandRequest) -> Bool {
        guard !unpromptedVerbs.contains(request.verb) else { return false }
        return !SettingsStore.shared.settings.general.allowURLCommandsWithoutConfirmation
    }

    /// Asks before `run` executes the link's pinned request.
    func confirm(_ link: PinnedLink, url: String, run: @escaping (CommandRequest, @escaping () -> Void) -> Void) {
        guard queue.count < Self.maxQueued else {
            Log.warning(automationLog, "Ignoring link (too many links are waiting for confirmation): \(url)")
            return
        }
        queue.append(PendingLink(link: link, url: url, run: run))
        guard !isBusy else { return }
        isBusy = true
        scheduleNext()
    }

    /// From the run loop (default mode) rather than a main-queue block: a modal prompt inside a main-queue block would
    /// hold the main queue up, and the default mode keeps it out of menu tracking and other modal sessions.
    private func scheduleNext() {
        MainRunLoop.perform { [weak self] in self?.processNext() }
    }

    private func processNext() {
        guard !queue.isEmpty else {
            isBusy = false
            return
        }
        let next = queue.removeFirst()
        // "Don't ask again" may have been chosen for an earlier link while this one waited.
        guard !Self.needsConfirmation(next.link.request) || ask(next) else {
            Log.info(automationLog, "Link cancelled by the user: \(next.url)")
            continueWithNext()
            return
        }
        Log.info(automationLog, "Link allowed: \(next.url)")
        next.run(next.link.request) { [weak self] in self?.continueWithNext() }
    }

    private func continueWithNext() {
        if queue.isEmpty {
            isBusy = false
        } else {
            scheduleNext()
        }
    }

    /// Shows the prompt (modal). Returns true when the user allowed the link.
    private func ask(_ pending: PendingLink) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = pending.link.warnings.isEmpty ? .warning : .critical
        alert.messageText = "Allow this link to change your displays?"
        var text = "A web page or another app opened an Ekran link that will:\n\n"
        text += LinkDescription.lines(for: pending.link).joined(separator: "\n")
        let url = pending.url.count > 300 ? String(pending.url.prefix(300)) + "…" : pending.url
        text += "\n\nLink: \(url)"
        alert.informativeText = text
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again for links"
        alert.window.level = .floating
        let allowed = alert.runModal() == .alertFirstButtonReturn
        if allowed, alert.suppressionButton?.state == .on {
            SettingsStore.shared.update { $0.general.allowURLCommandsWithoutConfirmation = true }
            Log.info(automationLog, "Links may now change displays without asking (chosen in the link prompt)")
        }
        return allowed
    }
}

/// The decoded command of a link in plain words: what it does, what it acts on (as pinned), which values.
enum LinkDescription {
    static func lines(for link: PinnedLink) -> [String] {
        let request = link.request
        var lines = [action(request)] + link.targets
        var options = request.options
        options.removeValue(forKey: "json")
        for key in link.shownOptions { options.removeValue(forKey: key) }
        for (key, value) in options.sorted(by: { $0.key < $1.key }) {
            let shown = value == "true" ? "yes" : (value.count > 120 ? String(value.prefix(120)) + "…" : value)
            lines.append("\(label(forOption: key)): \(shown)")
        }
        let extra = request.positional.dropFirst(hasSubcommand(request.verb) ? 1 : 0)
        if !extra.isEmpty { lines.append("Arguments: \(extra.joined(separator: " "))") }
        if !link.warnings.isEmpty { lines += [""] + link.warnings }
        return lines
    }

    private static func hasSubcommand(_ verb: String) -> Bool {
        ["toggle", "virtual", "preset", "pip", "ddc", "profile", "colors", "sidecar", "protection", "hidpi", "rotate"].contains(verb)
    }

    private static func action(_ request: CommandRequest) -> String {
        let spec = CommandExecutor.specs[request.verb]
        // The subcommand as the executor will read it ("write" → "set"), or the verb's default one.
        let raw = request.positional.first?.lowercased()
        let sub = spec.flatMap { spec -> String? in
            guard !spec.subcommands.isEmpty else { return raw }
            return raw.map { spec.aliases[$0] ?? $0 } ?? spec.defaultSubcommand
        } ?? raw
        switch request.verb {
        case "set": return "Change display settings"
        case "confirm": return "Keep a resolution that is waiting for confirmation"
        case "revert": return "Undo a resolution that is waiting for confirmation"
        case "toggle": return "Turn \(sub ?? "a feature") on or off"
        case "connect", "reconnect":
            return request.options["display"] == nil ? "Reconnect every disconnected display" : "Reconnect a display"
        case "disconnect": return "Disconnect a display"
        case "main": return "Make a display the main display (menu bar)"
        case "mirror":
            let stop = request.options["of"].map { ["none", "off", "stop", "false"].contains($0.lowercased()) } ?? true
            return stop ? "Stop mirroring" : "Mirror a display"
        case "rotate": return "Rotate a display" + (sub.map { " to \($0)°" } ?? "")
        case "hidpi":
            switch sub {
            case "on": return "Turn HiDPI mirroring on"
            case "off": return "Turn HiDPI mirroring off"
            default: return "Turn HiDPI mirroring on or off"
            }
        case "color": return "Change color adjustments"
        case "profile": return sub == "set" ? "Change the color profile" : "List color profiles"
        case "colors": return "Restore the system colors"
        case "ddc":
            switch sub {
            case "set": return "Write a raw DDC/CI value to a monitor"
            case "get": return "Read a raw DDC/CI value from a monitor"
            default: return "Read a monitor's DDC/CI capabilities"
            }
        case "virtual":
            switch sub {
            case "connect": return "Connect a virtual screen"
            case "disconnect": return "Disconnect a virtual screen"
            case "toggle": return "Connect or disconnect a virtual screen"
            case "create": return "Create a virtual screen"
            case "delete": return "Delete a virtual screen"
            default: return "List virtual screens"
            }
        case "preset":
            switch sub {
            case "apply": return "Apply a configuration preset"
            case "save": return "Save the current configuration as a preset"
            case "delete": return "Delete a configuration preset"
            default: return "List configuration presets"
            }
        case "sidecar":
            switch sub {
            case "connect": return "Connect an iPad with Sidecar"
            case "disconnect": return "Disconnect a Sidecar iPad"
            default: return "List Sidecar devices"
            }
        case "pip":
            switch sub {
            case "start": return "Start Picture in Picture or a full-screen stream"
            case "stop": return "Stop Picture in Picture windows or streams"
            case "windows": return "List open windows (with their titles)"
            default: return "List Picture in Picture windows and streams"
            }
        case "protection":
            switch sub {
            case "on": return "Turn configuration protection on"
            case "off": return "Turn configuration protection off"
            default: return "Show whether configuration protection is on"
            }
        case "quit": return "Quit Ekran"
        default: return "Run the command “\(request.verb)”"
        }
    }

    private static func label(forOption key: String) -> String {
        switch key {
        case "xdr": return "XDR brightness"
        case "hdr": return "HDR"
        case "input": return "Input source"
        case "keep": return "Keep without asking"
        case "of": return "Mirror of"
        case "id": return "ID"
        case "fps": return "Frame rate"
        case "click-through": return "Click-through"
        case "black": return "Black level"
        case "code": return "VCP code"
        case "force": return "Force"
        default: return key.prefix(1).uppercased() + key.dropFirst()
        }
    }
}

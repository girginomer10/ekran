import Foundation
import CoreGraphics
import EkranCore

/// Result of a command: human-readable text plus a JSON-compatible value. Non-empty `errors` → ok = false
/// (used for partial failures, e.g. `set --display=all` where one display lacks DDC).
struct CommandResult {
    var text: String
    var json: Any
    var errors: [String] = []
}

/// Answers one command exactly once (main thread only). Most commands answer right away. A command that waits for
/// hardware or the system (DDC, Sidecar) arms a `timeout` and answers from the operation's completion, returning to
/// the run loop meanwhile; whichever comes first wins and every later answer is dropped.
final class CommandReply {
    private var deliver: ((Result<CommandResult, Error>) -> Void)?
    private var timer: Timer?

    init(_ deliver: @escaping (Result<CommandResult, Error>) -> Void) {
        self.deliver = deliver
    }

    /// True once the command has answered (a completion arriving after its timeout finds this set).
    var isAnswered: Bool { deliver == nil }
    /// A timeout is armed: the command answers later.
    var isWaiting: Bool { timer != nil }

    func succeed(_ result: CommandResult) { finish(.success(result)) }
    func fail(_ error: Error) { finish(.failure(error)) }

    /// Answers with `fallback()` unless the command has answered within `seconds`. The timer runs in the common modes,
    /// so it also fires while a menu or a modal panel is open, and it keeps the reply alive until then: a completion
    /// that never arrives can't leave the command unanswered.
    func timeout(after seconds: TimeInterval, _ fallback: @escaping () -> Result<CommandResult, Error>) {
        timer?.invalidate()
        timer = MainRunLoop.schedule(after: seconds, inModes: [.common]) { [self] in
            guard !isAnswered else { return }
            finish(fallback())
        }
    }

    private func finish(_ result: Result<CommandResult, Error>) {
        guard let deliver else { return }
        self.deliver = nil
        timer?.invalidate()
        timer = nil
        deliver(result)
    }
}

/// The CLI / URL-scheme command language (see CommandHelp.usage). Runs on the main thread, one command at a time.
/// Long operations (presets, reconnects) are started and reported as "…ing". Operations whose result arrives
/// asynchronously (DDC transfers, Sidecar) answer from their completion (with a timeout); the main thread never waits
/// for them, not even in a nested run loop, so the app keeps handling events, hotkeys and its own panels meanwhile.
final class CommandExecutor {
    unowned let presets: PresetEngine
    unowned let actions: DisplayActions
    unowned let protection: ConfigurationProtection
    /// Commands waiting for the one that runs (FIFO). A command that waits for hardware holds the next one back, so
    /// commands from the CLI and from links never interleave.
    private var queue: [(request: CommandRequest, completion: (CommandResponse) -> Void)] = []
    private var isBusy = false

    init(presets: PresetEngine, actions: DisplayActions, protection: ConfigurationProtection) {
        self.presets = presets
        self.actions = actions
        self.protection = protection
    }

    struct Context {
        let verb: String
        /// The canonical subcommand for verbs that have them (`ddc get` → "get").
        let subcommand: String?
        /// Positional arguments after the verb (and after the subcommand).
        let positional: [String]
        let options: [String: String]
        /// Usage line of the verb or subcommand (for error messages).
        let usage: String

        func option(_ name: String) -> String? { options[name] }
        func positional(_ index: Int) -> String? { index < positional.count ? positional[index] : nil }
        /// A switch such as --keep: true when given without a value or with a true-like value.
        func flag(_ name: String) -> Bool { options[name].map { CommandValues.boolValue($0) ?? false } ?? false }
    }

    struct Sub {
        let options: [String]
        let requiredOptions: [String]
        let usage: String
        /// Positional arguments allowed after the subcommand (a name: `ekran preset apply Desk`).
        let maxArguments: Int
        /// Pure subcommand-specific validation (reusing the same static parsers the handlers call).
        let validate: ((Context) throws -> Void)?
        init(_ options: [String], _ usage: String, required: [String] = [], arguments: Int = 0,
             validate: ((Context) throws -> Void)? = nil) {
            self.options = options
            self.requiredOptions = required
            self.usage = usage
            self.maxArguments = arguments
            self.validate = validate
        }
    }

    struct Spec {
        /// Options of a verb without subcommands.
        var options: [String]
        /// Options that must be present for a verb without subcommands.
        var requiredOptions: [String]
        var subcommands: [String: Sub]
        /// Alternative spellings of subcommands ("remove" → "delete").
        var aliases: [String: String]
        /// Subcommand used when none is given (nil = one is required).
        var defaultSubcommand: String?
        /// Noun used in missing/unknown subcommand errors ("command", "property", "feature").
        var subcommandKind: String
        /// When true, `ekran help <verb>` prints `usage` on one line instead of listing every subcommand.
        var compactHelp: Bool
        /// Positional arguments allowed after a verb without subcommands.
        var maxArguments: Int
        var needsServices: Bool
        var usage: String
        /// Pure verb-specific validation (reusing the same static parsers the handlers call).
        var validate: ((Context) throws -> Void)?
        /// Runs the command and answers through the reply, exactly once. Throwing answers with the error (unless the
        /// command answered already).
        let run: (CommandExecutor, Context, CommandReply) throws -> Void

        /// A command that answers right away with what `run` returns.
        init(options: [String] = [], required: [String] = [], subcommands: [String: Sub] = [:],
             aliases: [String: String] = [:], defaultSubcommand: String? = nil, subcommandKind: String = "command",
             compactHelp: Bool = false, maxArguments: Int = 0, needsServices: Bool = true, usage: String,
             validate: ((Context) throws -> Void)? = nil,
             run: @escaping (CommandExecutor, Context) throws -> CommandResult) {
            self.init(options: options, requiredOptions: required, subcommands: subcommands, aliases: aliases,
                      defaultSubcommand: defaultSubcommand, subcommandKind: subcommandKind, compactHelp: compactHelp,
                      maxArguments: maxArguments, needsServices: needsServices, usage: usage, validate: validate,
                      replying: { executor, context, reply in reply.succeed(try run(executor, context)) })
        }

        /// A command that may answer later, from the completion of an operation it waits for (see CommandReply).
        static func waiting(options: [String] = [], required: [String] = [], subcommands: [String: Sub] = [:],
                            aliases: [String: String] = [:], defaultSubcommand: String? = nil,
                            subcommandKind: String = "command", compactHelp: Bool = false, usage: String,
                            validate: ((Context) throws -> Void)? = nil,
                            run: @escaping (CommandExecutor, Context, CommandReply) throws -> Void) -> Spec {
            Spec(options: options, requiredOptions: required, subcommands: subcommands, aliases: aliases,
                 defaultSubcommand: defaultSubcommand, subcommandKind: subcommandKind, compactHelp: compactHelp,
                 maxArguments: 0, needsServices: true, usage: usage, validate: validate, replying: run)
        }

        private init(options: [String], requiredOptions: [String], subcommands: [String: Sub], aliases: [String: String],
                     defaultSubcommand: String?, subcommandKind: String, compactHelp: Bool, maxArguments: Int,
                     needsServices: Bool, usage: String, validate: ((Context) throws -> Void)?,
                     replying: @escaping (CommandExecutor, Context, CommandReply) throws -> Void) {
            self.options = options
            self.requiredOptions = requiredOptions
            self.subcommands = subcommands
            self.aliases = aliases
            self.defaultSubcommand = defaultSubcommand
            self.subcommandKind = subcommandKind
            self.compactHelp = compactHelp
            self.maxArguments = maxArguments
            self.needsServices = needsServices
            self.usage = usage
            self.validate = validate
            self.run = replying
        }
    }

    static let specs: [String: Spec] = [
        "help": Spec(maxArguments: 1, needsServices: false, usage: "ekran help [command]",
                     validate: validateHelp) { try $0.help($1) },
        "version": Spec(needsServices: false, usage: "ekran version") { $0.version($1) },
        "list": Spec(usage: "ekran list") { $0.list($1) },
        "get": Spec(subcommands: Dictionary(uniqueKeysWithValues: properties.map {
                        ($0, Sub(["display"], "ekran get \($0) [--display=D]"))
                    }),
                    subcommandKind: "property", compactHelp: true,
                    usage: "ekran get <\(properties.joined(separator: "|"))> [--display=D]") { try $0.get($1) },
        "set": Spec(options: ["display", "brightness", "contrast", "volume", "mute", "xdr", "input", "resolution", "keep",
                              "rotation", "hdr", "underscan", "power", "preset"],
                    required: ["display"],
                    usage: "ekran set --display=D [--brightness=0-100] [--contrast=0-100] [--volume=0-100] [--mute=on|off] [--xdr=1.0-4.0] [--input=0x11|17|hdmi1] [--resolution=WxH[@Hz][h] [--keep]] [--rotation=0|90|180|270] [--hdr=on|off] [--underscan=N] [--power=on|standby|suspend|off|hardoff] [--preset=<name|number>]",
                    validate: { _ = try parseSetOperations($0) }) { try $0.set($1) },
        "confirm": Spec(options: ["display"], usage: "ekran confirm [--display=D]") { try $0.resolvePending($1, keep: true) },
        "revert": Spec(options: ["display"], usage: "ekran revert [--display=D]") { try $0.resolvePending($1, keep: false) },
        "toggle": Spec(subcommands: Dictionary(uniqueKeysWithValues: features.map {
                           ($0, Sub(["display"], "ekran toggle \($0) [--display=D]"))
                       }),
                       subcommandKind: "feature", compactHelp: true,
                       usage: "ekran toggle <\(features.joined(separator: "|"))> [--display=D]") { try $0.toggle($1) },
        "connect": Spec(options: ["display"], required: ["display"], usage: "ekran connect --display=D",
                        validate: { try rejectAll($0) }) { try $0.connect($1) },
        "disconnect": Spec(options: ["display"], required: ["display"], usage: "ekran disconnect --display=D",
                           validate: { try rejectAll($0) }) { try $0.disconnect($1) },
        "reconnect": Spec(options: ["display"], usage: "ekran reconnect [--display=D]",
                          validate: { try rejectAll($0) }) { try $0.reconnect($1) },
        "main": Spec(options: ["display"], required: ["display"], usage: "ekran main --display=D",
                     validate: { try rejectAll($0) }) { try $0.main($1) },
        "mirror": Spec(options: ["display", "of"], required: ["display"], usage: "ekran mirror --display=D [--of=M]",
                       validate: { try rejectAll($0); try rejectAll($0, option: "of") }) { try $0.mirror($1) },
        "rotate": Spec(options: ["display"], required: ["display"], maxArguments: 1,
                       usage: "ekran rotate [0|90|180|270] --display=D",
                       validate: { try rejectAll($0); _ = try parseRotateDegrees($0) }) { try $0.rotate($1) },
        "hidpi": Spec(subcommands: ["on": Sub(["display", "resolution"], "ekran hidpi on [--display=D] [--resolution=WxH]",
                                              validate: { try rejectAll($0); _ = try parseHiDPIResolution($0) }),
                                    "off": Sub(["display"], "ekran hidpi off [--display=D]",
                                               validate: { try rejectAll($0) }),
                                    "toggle": Sub(["display", "resolution"], "ekran hidpi toggle [--display=D] [--resolution=WxH]",
                                                  validate: { try rejectAll($0); _ = try parseHiDPIResolution($0) })],
                      aliases: ["enable": "on", "disable": "off"], defaultSubcommand: "toggle",
                      usage: "ekran hidpi [on|off|toggle] [--display=D] [--resolution=WxH]") { try $0.hidpi($1) },
        "identify": Spec(usage: "ekran identify") { $0.identify($1) },
        "color": Spec(options: ["display", "gamma", "contrast", "red", "green", "blue", "temperature", "black", "invert", "reset"],
                      required: ["display"],
                      usage: "ekran color --display=D [--gamma=0.3-3.0] [--contrast=0.5-1.5] [--red=0-100] [--green=0-100] [--blue=0-100] [--temperature=1900-10000] [--black=0-30] [--invert=on|off] [--reset]",
                      validate: { _ = try parseColorChange($0) }) { try $0.color($1) },
        "profile": Spec(subcommands: ["list": Sub(["display"], "ekran profile list [--display=D]",
                                                  validate: { try rejectAll($0) }),
                                      "set": Sub(["display", "name", "path", "factory"],
                                                 "ekran profile set --display=D --name=N | --path=P | --factory",
                                                 required: ["display"],
                                                 validate: { try rejectAll($0); _ = try parseProfileSelection($0) })],
                        defaultSubcommand: "list", usage: "ekran profile list|set") { try $0.profile($1) },
        "colors": Spec(subcommands: ["restore": Sub([], "ekran colors restore")], aliases: ["reset": "restore"],
                       usage: "ekran colors restore") { try $0.colors($1) },
        "ddc": .waiting(subcommands: ["get": Sub(["display", "code"], "ekran ddc get --display=D --code=0xNN",
                                                 required: ["display", "code"],
                                                 validate: { try rejectAll($0); _ = try parseDDCGet($0) }),
                                      "set": Sub(["display", "code", "value", "force"],
                                                 "ekran ddc set --display=D --code=0xNN --value=N [--force]",
                                                 required: ["display", "code", "value"],
                                                 validate: { try rejectAll($0); _ = try parseDDCSet($0) }),
                                      "capabilities": Sub(["display"], "ekran ddc capabilities --display=D",
                                                          required: ["display"],
                                                          validate: { try rejectAll($0) })],
                        aliases: ["read": "get", "write": "set", "caps": "capabilities"],
                        usage: "ekran ddc get|set|capabilities --display=D") { try $0.ddc($1, $2) },
        "virtual": Spec(subcommands: ["list": Sub([], "ekran virtual list"),
                                      "connect": Sub(["name", "id"], "ekran virtual connect [--name=N | --id=UUID]", arguments: 1,
                                                     validate: { _ = try parseEntitySelector($0, kind: "virtual screen", listCommand: "ekran virtual list") }),
                                      "disconnect": Sub(["name", "id"], "ekran virtual disconnect [--name=N | --id=UUID]", arguments: 1,
                                                        validate: { _ = try parseEntitySelector($0, kind: "virtual screen", listCommand: "ekran virtual list") }),
                                      "toggle": Sub(["name", "id"], "ekran virtual toggle [--name=N | --id=UUID]", arguments: 1,
                                                    validate: { _ = try parseEntitySelector($0, kind: "virtual screen", listCommand: "ekran virtual list") }),
                                      "delete": Sub(["name", "id"], "ekran virtual delete [--name=N | --id=UUID]", arguments: 1,
                                                    validate: { _ = try parseEntitySelector($0, kind: "virtual screen", listCommand: "ekran virtual list") }),
                                      "create": Sub(["name", "width", "height", "hidpi", "refresh", "connect"],
                                                    "ekran virtual create --name=N --width=W --height=H [--hidpi] [--refresh=Hz] [--connect]",
                                                    arguments: 1, validate: { _ = try parseVirtualCreate($0) })],
                        aliases: ["remove": "delete", "add": "create", "new": "create"], defaultSubcommand: "list",
                        usage: "ekran virtual list|connect|disconnect|toggle|create|delete") { try $0.virtual($1) },
        "preset": Spec(subcommands: ["list": Sub([], "ekran preset list"),
                                     "apply": Sub(["name", "id"], "ekran preset apply [--name=N | --id=UUID]", arguments: 1,
                                                  validate: { _ = try parseEntitySelector($0, kind: "preset", listCommand: "ekran preset list") }),
                                     "save": Sub(["name", "id"], "ekran preset save --name=N | --id=UUID", arguments: 1,
                                                 validate: { _ = try parsePresetSave($0) }),
                                     "delete": Sub(["name", "id"], "ekran preset delete [--name=N | --id=UUID]", arguments: 1,
                                                   validate: { _ = try parseEntitySelector($0, kind: "preset", listCommand: "ekran preset list") })],
                       aliases: ["remove": "delete"], defaultSubcommand: "list",
                       usage: "ekran preset list|apply|save|delete [--name=N | --id=UUID]") { try $0.preset($1) },
        "sidecar": .waiting(subcommands: ["list": Sub([], "ekran sidecar list"),
                                          "connect": Sub(["name"], "ekran sidecar connect [--name=N]", arguments: 1,
                                                         validate: { _ = try parseSidecarName($0) }),
                                          "disconnect": Sub(["name"], "ekran sidecar disconnect [--name=N]", arguments: 1,
                                                            validate: { _ = try parseSidecarName($0) })],
                            defaultSubcommand: "list",
                            usage: "ekran sidecar list|connect|disconnect [--name=N]") { try $0.sidecar($1, $2) },
        "pip": Spec(subcommands: ["start": Sub(["display", "window", "target", "crop", "flip", "rotation", "opacity", "fps", "click-through"],
                                               "ekran pip start [--display=D | --window=W] [--target=T] [--crop=x,y,w,h] [--flip=h|v|hv] [--rotation=0|90|180|270] [--opacity=0.1-1] [--fps=1-240] [--click-through=on|off]",
                                               validate: { _ = try parsePIPStart($0) }),
                                  "list": Sub([], "ekran pip list"),
                                  "windows": Sub([], "ekran pip windows"),
                                  "stop": Sub(["display", "target", "window", "all"],
                                              "ekran pip stop [--display=D] [--target=T] [--window=W] [--all]",
                                              validate: validatePIPStop)],
                    defaultSubcommand: "list", usage: "ekran pip start|list|windows|stop") { try $0.pip($1) },
        "protection": Spec(subcommands: ["on": Sub([], "ekran protection on"), "off": Sub([], "ekran protection off"),
                                         "status": Sub([], "ekran protection status")],
                           aliases: ["enable": "on", "disable": "off"], defaultSubcommand: "status",
                           usage: "ekran protection on|off|status") { try $0.protectionCommand($1) },
        "settings": Spec(options: ["tab", "display"], needsServices: false,
                         usage: "ekran settings [--tab=TAB] [--display=D]",
                         validate: { try rejectAll($0); _ = try parseSettingsTab($0) }) { try $0.settings($1) },
        "menu": Spec(needsServices: false, usage: "ekran menu") { try $0.menu($1) },
        "quit": Spec(needsServices: false, usage: "ekran quit") { try $0.quit($1) },
    ]

    /// Options that take a value (a bare `--display` arrives as "true" from the CLI parser).
    static let valueOptions: Set<String> = [
        "display", "brightness", "contrast", "volume", "xdr", "input", "resolution", "rotation", "of", "name", "id", "target",
        "tab", "underscan", "power", "preset", "gamma", "red", "green", "blue", "temperature", "black", "path", "code", "value",
        "width", "height", "refresh", "window", "crop", "flip", "opacity", "fps",
    ]

    /// Switches: given on their own (`--keep`), or with a true/false-like value.
    static let flagOptions: Set<String> = ["keep", "force", "hidpi", "connect", "reset", "all", "factory"]

    // MARK: Entry points

    /// Runs `request` after the commands queued before it. `completion` is called exactly once, on the main thread,
    /// from the run loop (common modes), never synchronously inside this call. A command that waits for hardware or
    /// the system returns to the run loop meanwhile and holds the next queued command back until it has answered.
    func execute(_ request: CommandRequest, completion: @escaping (CommandResponse) -> Void) {
        guard Thread.isMainThread else {
            // From the run loop rather than a main-queue block, like every other start of a command.
            MainRunLoop.perform(inModes: [.common]) { [self] in execute(request, completion: completion) }
            return
        }
        queue.append((request, completion))
        runNextCommand()
    }

    private func runNextCommand() {
        guard !isBusy, !queue.isEmpty else { return }
        let (request, completion) = queue.removeFirst()
        isBusy = true
        run(request) { [weak self] response in
            self?.isBusy = false
            completion(response)
            self?.runNextCommand()
        }
    }

    /// Why `request` can't run (unknown command, subcommand or option, missing or malformed values that are checked
    /// without looking at the displays); nil when it is well-formed. Pure: no app state, no services (see
    /// CommandHelp.problem(with:), which the command line tool uses before it starts Ekran).
    static func problem(with request: CommandRequest) -> String? {
        do {
            _ = try prepare(request)
            return nil
        } catch {
            return errorMessage(error)
        }
    }

    /// Used to reject malformed links before asking.
    func problem(with request: CommandRequest) -> String? {
        Self.problem(with: request)
    }

    /// Runs one command; `deliver` gets its response exactly once, later, from the main run loop.
    private func run(_ request: CommandRequest, deliver: @escaping (CommandResponse) -> Void) {
        // --json applies to every command (including errors), so it is read before anything is validated.
        let json = request.options.first { $0.key.lowercased() == "json" }.map { CommandValues.isTruthy($0.value) } ?? false
        Log.info(automationLog, "Command: \(Self.describe(request))")
        let verb = request.verb.trimmed.lowercased()
        let reply = CommandReply { result in
            let response = Self.response(to: request, verb: verb, json: json, result)
            // Common modes: the answer also gets out while a menu or a modal panel is open.
            MainRunLoop.perform(inModes: [.common]) { deliver(response) }
        }
        do {
            let (spec, context) = try Self.prepare(request)
            if spec.needsServices && !Displays.servicesReady {
                throw EkranError("Ekran is still starting up. Try again in a moment.")
            }
            try spec.run(self, context, reply)
            // A command that neither answered nor armed a timeout would hold every later command back.
            if !reply.isAnswered && !reply.isWaiting {
                Log.error(automationLog, "Command '\(verb)' returned without answering")
                reply.fail(EkranError("The command did not finish."))
            }
        } catch {
            reply.fail(error)
        }
    }

    private static func response(to request: CommandRequest, verb: String, json: Bool,
                                 _ result: Result<CommandResult, Error>) -> CommandResponse {
        switch result {
        case .success(let result):
            if result.errors.isEmpty {
                let output = json ? CommandOutput.jsonString(result.json) : result.text
                return CommandResponse(id: request.id, ok: true, output: output)
            }
            let message = result.errors.joined(separator: "\n")
            Log.info(automationLog, "Command '\(verb)' finished with errors: \(message)")
            let output: String
            if json {
                var payload = (result.json as? [String: Any]) ?? ["result": result.json]
                payload["ok"] = false
                payload["error"] = message
                if payload["errors"] == nil { payload["errors"] = result.errors }
                output = CommandOutput.jsonString(payload)
            } else {
                output = result.text
            }
            return CommandResponse(id: request.id, ok: false, output: output, error: message)
        case .failure(let error):
            let message = errorMessage(error)
            Log.info(automationLog, "Command '\(verb)' failed: \(message)")
            let output = json ? CommandOutput.jsonString(["ok": false, "error": message]) : ""
            return CommandResponse(id: request.id, ok: false, output: output, error: message)
        }
    }

    /// Normalizes and validates a request: verb, subcommand/property/feature, option names and shapes, argument count,
    /// required options, pure option values and invalid option combinations. Pure (specs and value parsers only), so
    /// the CLI and link pre-check can reject every syntax/usage error without starting or querying Ekran.
    static func prepare(_ request: CommandRequest) throws -> (Spec, Context) {
        var options: [String: String] = [:]
        for (key, value) in request.options { options[key.lowercased()] = value }
        if let rawJSON = options.removeValue(forKey: "json") {
            guard rawJSON.trimmed.isEmpty || CommandValues.boolValue(rawJSON) != nil else {
                throw EkranError("--json is a switch: use it on its own (e.g. --json), without a value.")
            }
        }
        let verb = request.verb.trimmed.lowercased()
        guard let spec = Self.specs[verb] else { throw unknownVerb(verb) }

        var arguments = request.positional
        var subcommand: String?
        var allowed = spec.options
        var required = spec.requiredOptions
        var usage = spec.usage
        var maxArguments = spec.maxArguments
        var validator = spec.validate
        if !spec.subcommands.isEmpty {
            let names = spec.subcommands.keys.sorted()
            if let first = arguments.first {
                let raw = first.trimmed.lowercased()
                let canonical = spec.aliases[raw] ?? raw
                guard let sub = spec.subcommands[canonical] else {
                    var message = "Unknown \(verb) \(spec.subcommandKind) “\(first)”."
                    if let guess = CommandValues.suggestion(raw, among: names) { message += " Did you mean “\(guess)”?" }
                    throw EkranError(message + " Use \(orList(names)).\nUsage: \(spec.usage)")
                }
                subcommand = canonical
                allowed = sub.options
                required = sub.requiredOptions
                usage = sub.usage
                maxArguments = sub.maxArguments
                validator = sub.validate ?? spec.validate
                arguments.removeFirst()
            } else if let fallback = spec.defaultSubcommand, let sub = spec.subcommands[fallback] {
                subcommand = fallback
                allowed = sub.options
                required = sub.requiredOptions
                usage = sub.usage
                maxArguments = sub.maxArguments
                validator = sub.validate ?? spec.validate
            } else {
                throw EkranError("Missing \(verb) \(spec.subcommandKind). Use \(orList(names)).\nUsage: \(spec.usage)")
            }
        }

        let context = Context(verb: verb, subcommand: subcommand, positional: arguments, options: options, usage: usage)
        let what = subcommand.map { "'\(verb) \($0)'" } ?? "'\(verb)'"
        for key in options.keys.sorted() where !allowed.contains(key) {
            var message = "Unknown option --\(key) for \(what)."
            if let guess = CommandValues.suggestion(key, among: allowed) { message += " Did you mean --\(guess)?" }
            message += allowed.isEmpty ? " \(what) takes no options." : " Valid options: \(allowed.map { "--\($0)" }.joined(separator: ", "))."
            throw EkranError(message + "\nUsage: \(usage)")
        }
        for (key, value) in options.sorted(by: { $0.key < $1.key }) {
            if Self.valueOptions.contains(key), value.trimmed.isEmpty || value == "true" {
                throw EkranError("--\(key) needs a value (e.g. --\(key)=\(example(for: key))).\nUsage: \(usage)")
            }
            if Self.flagOptions.contains(key), CommandValues.boolValue(value) == nil {
                throw EkranError("--\(key) is a switch: use it on its own (e.g. --\(key)), without a value.\nUsage: \(usage)")
            }
        }
        if arguments.count > maxArguments {
            throw EkranError("Unexpected argument “\(arguments[maxArguments])” for \(what).\nUsage: \(usage)")
        }
        for key in required {
            if key == "display" {
                _ = try Self.requireDisplay(context)
            } else {
                _ = try Self.requireOption(context, key)
            }
        }
        try validator?(context)
        return (spec, context)
    }

    /// Answers `help` (including `<command> [subcommand] --help` / `-h`) and `version` locally without app state.
    /// Returns nil for every other command.
    static func localResponse(for request: CommandRequest, version: String, build: String) -> CommandHelp.LocalResponse? {
        var lowerOptions: [String: String] = [:]
        for (key, value) in request.options { lowerOptions[key.lowercased()] = value }
        let json = lowerOptions["json"].map { CommandValues.isTruthy($0) } ?? false
        let verb = request.verb.trimmed.lowercased()

        // Bare `--help` / `-h` on any command (e.g. `ekran set --help`, `ekran ddc get -h`).
        // Non-bare forms like `--help=foo` fall through to `prepare` so they are rejected as unknown options.
        if lowerOptions["help"] == "true" || lowerOptions["h"] == "true" {
            return formatLocalResult(json: json) {
                try helpForFlag(verb: verb, positional: request.positional, options: lowerOptions)
            }
        }

        guard verb == "help" || verb == "version" else { return nil }
        return formatLocalResult(json: json) {
            let (_, context) = try prepare(request)
            if verb == "help" {
                return try helpResult(topic: context.positional(0))
            }
            return versionResult(version: version, build: build)
        }
    }

    private static func formatLocalResult(json: Bool, _ body: () throws -> CommandResult) -> CommandHelp.LocalResponse {
        do {
            let result = try body()
            let output = json ? CommandOutput.jsonString(result.json) : result.text
            return CommandHelp.LocalResponse(ok: true, output: output)
        } catch {
            let message = errorMessage(error)
            let output = json ? CommandOutput.jsonString(["ok": false, "error": message]) : ""
            return CommandHelp.LocalResponse(ok: false, output: output, error: message)
        }
    }

    private static func helpForFlag(verb: String, positional: [String], options: [String: String]) throws -> CommandResult {
        var remaining = options
        if let rawJSON = remaining.removeValue(forKey: "json") {
            guard rawJSON.trimmed.isEmpty || CommandValues.boolValue(rawJSON) != nil else {
                throw EkranError("--json is a switch: use it on its own (e.g. --json), without a value.")
            }
        }
        if remaining["help"] == "true" { remaining.removeValue(forKey: "help") }
        if remaining["h"] == "true" { remaining.removeValue(forKey: "h") }

        guard let spec = Self.specs[verb] else { throw unknownVerb(verb) }
        if let bad = remaining.keys.sorted().first {
            throw EkranError("Unknown option --\(bad) for 'help'. 'help' takes no options.\nUsage: \(spec.usage)")
        }
        if positional.isEmpty {
            return try helpResult(topic: verb)
        }
        if !spec.subcommands.isEmpty {
            let raw = positional[0].trimmed.lowercased()
            let canonical = spec.aliases[raw] ?? raw
            guard let sub = spec.subcommands[canonical] else {
                let names = spec.subcommands.keys.sorted()
                var message = "Unknown \(verb) \(spec.subcommandKind) “\(positional[0])”."
                if let guess = CommandValues.suggestion(raw, among: names) { message += " Did you mean “\(guess)”?" }
                throw EkranError(message + " Use \(orList(names)).\nUsage: \(spec.usage)")
            }
            if positional.count > 1 {
                throw EkranError("Unexpected argument “\(positional[1])” for '\(verb) \(canonical)'.\nUsage: \(sub.usage)")
            }
            return CommandResult(text: "Usage:\n  \(sub.usage)", json: ["command": "\(verb) \(canonical)", "usage": [sub.usage]])
        }
        if verb == "help", positional.count == 1 {
            return try helpResult(topic: positional[0])
        }
        throw EkranError("Unexpected argument “\(positional[0])” for '\(verb)'.\nUsage: \(spec.usage)")
    }

    private static func validateHelp(_ context: Context) throws {
        if let topic = context.positional(0) {
            let normalized = topic.trimmed.lowercased()
            guard Self.specs[normalized] != nil else { throw Self.unknownVerb(normalized) }
        }
    }

    static func rejectAll(_ context: Context, option: String = "display") throws {
        if let value = context.option(option), value.trimmed.lowercased() == "all" {
            throw EkranError("“all” can't be used here — choose one display.")
        }
    }

    private static func describe(_ request: CommandRequest) -> String {
        var parts = [request.verb] + request.positional
        parts += request.options.sorted { $0.key < $1.key }.map { "--\($0.key)=\($0.value)" }
        return parts.joined(separator: " ")
    }

    private static func unknownVerb(_ verb: String) -> EkranError {
        guard !verb.isEmpty else { return EkranError("Missing command.\n\n\(CommandHelp.usage)") }
        var message = "Unknown command “\(verb)”."
        if let guess = CommandValues.suggestion(verb, among: Array(Self.specs.keys)) { message += " Did you mean “\(guess)”?" }
        return EkranError(message + " Run 'ekran help' for the list of commands.")
    }

    static func example(for option: String) -> String {
        switch option {
        case "display", "of", "target": return "main"
        case "brightness", "contrast", "volume": return "50"
        case "xdr": return "1.5"
        case "input": return "0x11"
        case "resolution": return "1920x1080"
        case "rotation": return "90"
        case "name": return "Desk"
        case "id": return "UUID"
        case "tab": return "displays"
        case "underscan": return "10"
        case "power": return "standby"
        case "preset": return "1"
        case "gamma": return "1.2"
        case "red", "green", "blue": return "90"
        case "temperature": return "5000"
        case "black": return "5"
        case "path": return "~/Library/ColorSync/Profiles/Custom.icc"
        case "code": return "0x10"
        case "value": return "50"
        case "width": return "1920"
        case "height": return "1080"
        case "refresh": return "60"
        case "window": return "Safari"
        case "crop": return "0,0,0.5,1"
        case "flip": return "h"
        case "opacity": return "0.8"
        case "fps": return "30"
        default: return "value"
        }
    }

    // MARK: Shared helpers

    static func orList(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " or " + items.last!
        }
    }

    static func requireDisplay(_ context: Context) throws -> String {
        guard let selector = context.option("display") else {
            throw EkranError("Choose a display with --display=D (main, builtin, mouse, a display ID or a name).\nUsage: \(context.usage)")
        }
        return selector
    }

    func requireDisplay(_ context: Context) throws -> String {
        try Self.requireDisplay(context)
    }

    static func requireOption(_ context: Context, _ name: String) throws -> String {
        guard let value = context.option(name) else {
            throw EkranError("--\(name) is required (e.g. --\(name)=\(Self.example(for: name))).\nUsage: \(context.usage)")
        }
        return value
    }

    func requireOption(_ context: Context, _ name: String) throws -> String {
        try Self.requireOption(context, name)
    }

    func message(_ error: Error) -> String { Self.errorMessage(error) }

    static func errorMessage(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }

    func header(_ info: DisplayInfo) -> [String: Any] { ["id": Int(info.id), "name": Displays.name(info)] }

    func requireScreenRecording() throws {
        guard !Services.stream.hasScreenCapturePermission else { return }
        Services.stream.requestScreenCapturePermission()
        throw EkranError("Ekran needs Screen Recording permission for Picture in Picture and streaming. Allow it in System Settings › Privacy & Security › Screen & System Audio Recording, then try again.")
    }

    // MARK: help / version / list

    static func helpResult(topic: String?) throws -> CommandResult {
        guard let raw = topic else {
            return CommandResult(text: CommandHelp.usage, json: ["usage": CommandHelp.usage])
        }
        let normalized = raw.trimmed.lowercased()
        guard let spec = Self.specs[normalized] else { throw Self.unknownVerb(normalized) }
        let lines = (spec.subcommands.isEmpty || spec.compactHelp)
            ? [spec.usage]
            : spec.subcommands.keys.sorted().compactMap { spec.subcommands[$0]?.usage }
        return CommandResult(text: "Usage:\n" + lines.map { "  " + $0 }.joined(separator: "\n"),
                             json: ["command": normalized, "usage": lines])
    }

    static func versionResult(version: String, build: String) -> CommandResult {
        CommandResult(text: "Ekran \(version) (\(build))", json: ["version": version, "build": build])
    }

    private func help(_ context: Context) throws -> CommandResult {
        try Self.helpResult(topic: context.positional(0))
    }

    private func version(_ context: Context) -> CommandResult {
        Self.versionResult(version: EkranApp.version, build: EkranApp.build)
    }

    private func list(_ context: Context) -> CommandResult {
        let state = AppState.shared
        let displays = Displays.userDisplays
        var text = displays.isEmpty ? "No displays are online." : displays.map { CommandOutput.describe($0) }.joined(separator: "\n")
        let configs = virtualConfigs()
        if !configs.isEmpty {
            text += "\n\nVirtual screens:\n" + configs.map { CommandOutput.describe(virtual: $0) }.joined(separator: "\n")
        }
        if !state.disconnectedDisplays.isEmpty {
            text += "\n\nDisconnected displays:\n" + state.disconnectedDisplays.map { CommandOutput.describe(disconnected: $0) }.joined(separator: "\n")
        }
        let json: [String: Any] = [
            "displays": displays.map { CommandOutput.json($0, maxXDR: actions.maxXDRBoost($0.id)) },
            "virtualScreens": configs.map { CommandOutput.json(virtual: $0) },
            "disconnected": state.disconnectedDisplays.map { CommandOutput.json(disconnected: $0) },
        ]
        return CommandResult(text: text, json: json)
    }

    // MARK: get

    static let properties = ["brightness", "contrast", "volume", "input", "resolution", "xdr", "hdr", "underscan", "presets",
                             "color", "profile", "info"]

    private func get(_ context: Context) throws -> CommandResult {
        guard let property = context.subcommand else {
            throw EkranError("Missing get property. Use \(Self.orList(Self.properties)).\nUsage: \(context.usage)")
        }
        let selector = context.option("display")
        let targets = try selector.map { try DisplaySelector.online($0, allowAll: true) } ?? Displays.userDisplays
        guard !targets.isEmpty else { throw EkranError("No displays are online.") }
        // One display → one object; "all" or no --display → a list (also when only one display is online).
        let single = selector.map { $0.trimmed.lowercased() != "all" } ?? false
        let multiline = property == "info" || property == "presets"

        var lines: [String] = []
        var items: [[String: Any]] = []
        for info in targets {
            let (text, fields) = read(property, of: info)
            if single {
                lines.append(text)
            } else if multiline {
                lines.append("[\(info.id)] \(Displays.name(info))\n\(text.indented())")
            } else {
                lines.append("[\(info.id)] \(Displays.name(info)): \(text)")
            }
            var item = header(info)
            fields.forEach { item[$0.key] = $0.value }
            items.append(item)
        }
        let separator = multiline && !single ? "\n\n" : "\n"
        return CommandResult(text: lines.joined(separator: separator), json: single ? items[0] : items)
    }

    private func read(_ property: String, of info: DisplayInfo) -> (String, [String: Any]) {
        let id = info.id
        let control = AppState.shared.control(id)
        switch property {
        case "brightness":
            let status = CommandOutput.brightnessStatus(for: id)
            return (status.getText, ["brightness": status.jsonBrightness,
                                     "backend": status.backend.rawValue, "pending": status.isPending])
        case "contrast":
            guard let contrast = control.contrast else { return ("unsupported", ["contrast": NSNull()]) }
            return (Format.percent(contrast), ["contrast": CommandOutput.jsonNumber(Format.percentNumber(contrast))])
        case "volume":
            guard let volume = control.volume else {
                return ("unsupported", ["volume": NSNull(), "muted": actions.isMuted(id).map { $0 as Any } ?? NSNull()])
            }
            let muted = actions.isMuted(id)
            return (Format.percent(volume) + (muted == true ? " (muted)" : ""),
                    ["volume": CommandOutput.jsonNumber(Format.percentNumber(volume)), "muted": muted.map { $0 as Any } ?? NSNull()])
        case "input":
            guard let value = control.inputSource else {
                let reason = Services.ddc.isAvailable(for: id) ? "unknown" : "unsupported"
                return (reason, ["input": NSNull()])
            }
            let name = InputNames.name(for: value, key: info.key)
            return ("\(name) (\(String(format: "0x%02X", value)))", ["input": Int(value), "inputName": name])
        case "resolution":
            guard let mode = CommandOutput.visibleMode(info) else { return ("unknown", ["resolution": NSNull()]) }
            var text = Format.mode(mode)
            var fields: [String: Any] = ["resolution": CommandOutput.modeJSON(mode)]
            if let pending = CommandOutput.pendingChange(info) {
                let seconds = max(0, Int(pending.deadline.timeIntervalSinceNow.rounded()))
                text += " (waiting for confirmation, reverts in \(seconds) s — keep it with: ekran confirm --display=\(id))"
                fields["pending"] = CommandOutput.pendingJSON(pending)
            }
            return (text, fields)
        case "xdr":
            let maxBoost = actions.maxXDRBoost(id)
            guard maxBoost > 1.01 else { return ("unsupported", ["xdr": NSNull(), "maxXDR": 1.0]) }
            let boost = Services.color.xdrBoost(for: id)
            let text = boost > 1.01 ? "\(Format.boost(boost)) (max \(Format.boost(maxBoost)))" : "off (max \(Format.boost(maxBoost)))"
            return (text, ["xdr": CommandOutput.jsonNumber(boost), "maxXDR": CommandOutput.jsonNumber(maxBoost)])
        case "hdr":
            guard info.supportsHDR else { return ("unsupported", ["hdr": NSNull()]) }
            return (Format.onOff(info.isHDREnabled), ["hdr": info.isHDREnabled])
        case "underscan":
            guard let range = Services.display.underscanRange(for: id) else { return ("unsupported", ["underscan": NSNull()]) }
            let value = Services.display.underscan(for: id)
            return ("\(value.map(String.init) ?? "unknown") (range \(range.lowerBound)–\(range.upperBound))",
                    ["underscan": value.map { $0 as Any } ?? NSNull(), "min": range.lowerBound, "max": range.upperBound])
        case "presets":
            let list = Services.display.presets(for: id)
            guard !list.isEmpty else { return ("No reference presets.", ["presets": [Any]()]) }
            let text = list.map { "\($0.isActive ? "*" : " ") \($0.id): \($0.name)\($0.isValid ? "" : " (unavailable)")" }.joined(separator: "\n")
            return (text, ["presets": list.map { ["id": $0.id, "name": $0.name, "active": $0.isActive, "valid": $0.isValid] as [String: Any] }])
        case "color":
            let adjustment = Services.color.adjustment(for: id)
            let text = Services.color.supportsGamma(id) ? CommandOutput.describe(adjustment: adjustment) : "unsupported (no gamma tables)"
            return (text, ["color": CommandOutput.json(adjustment: adjustment), "supported": Services.color.supportsGamma(id)])
        case "profile":
            guard let profile = Services.color.currentProfile(for: id) else { return ("unknown", ["profile": NSNull()]) }
            return ("\(profile.name) (\(profile.path))", ["profile": CommandOutput.json(profile: profile)])
        default: // info
            let rows = Services.display.infoRows(for: id)
            let text = rows.isEmpty ? "No information available." : rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
            var dict: [String: Any] = [:]
            rows.forEach { dict[$0.label] = $0.value }
            return (text, ["info": dict])
        }
    }

    // MARK: set

    private enum SetOperation {
        case preset(String)
        case resolution(ModeTools.ResolutionRequest, keep: Bool)
        case rotation(Int)
        case hdr(Bool)
        case underscan(Int)
        case brightness(CommandValues.Level)
        case xdr(Double)
        case contrast(CommandValues.Level)
        case volume(CommandValues.Level)
        case mute(Bool)
        case input(CommandValues.Input)
        case power(DDCPowerMode)

        /// Topology-changing operations first; the power mode last (standby or off ends DDC communication).
        var order: Int {
            switch self {
            case .preset: return 0
            case .resolution: return 1
            case .rotation: return 2
            case .hdr: return 3
            case .underscan: return 4
            case .brightness: return 5
            case .xdr: return 6
            case .contrast: return 7
            case .volume: return 8
            case .mute: return 9
            case .input: return 10
            case .power: return 11
            }
        }
    }

    private static func parseSetOperation(_ key: String, _ value: String, keep: Bool) throws -> SetOperation {
        switch key {
        case "brightness": return .brightness(try CommandValues.level(key, value))
        case "contrast": return .contrast(try CommandValues.level(key, value))
        case "volume": return .volume(try CommandValues.level(key, value))
        case "mute": return .mute(try CommandValues.bool(key, value))
        case "hdr": return .hdr(try CommandValues.bool(key, value))
        case "xdr": return .xdr(try CommandValues.xdr(value))
        case "input": return .input(try CommandValues.input(value))
        case "rotation": return .rotation(try CommandValues.rotation(value))
        case "underscan":
            guard let number = Int(value.trimmed) else { throw EkranError("--underscan must be a whole number (see 'ekran get underscan').") }
            return .underscan(number)
        case "power": return .power(try CommandValues.powerMode(value))
        case "preset": return .preset(value.trimmed)
        case "resolution":
            guard let request = ModeTools.parseResolution(value) else {
                throw EkranError("--resolution must look like 1920x1080, 1920x1080@60 or 1920x1080@60h (h = HiDPI).")
            }
            return .resolution(request, keep: keep)
        default:
            throw EkranError("Unknown option --\(key) for 'set'.")
        }
    }

    /// Pure parsing and combination checks for `set`, shared with `prepare`.
    private static func parseSetOperations(_ context: Context) throws -> [SetOperation] {
        let keep = context.flag("keep")
        if context.option("keep") != nil && context.option("resolution") == nil {
            throw EkranError("--keep goes with --resolution (it keeps a risky resolution without asking).\nUsage: \(context.usage)")
        }
        var operations: [SetOperation] = []
        for (key, value) in context.options.sorted(by: { $0.key < $1.key }) where key != "display" && key != "keep" {
            operations.append(try parseSetOperation(key, value, keep: keep))
        }
        guard !operations.isEmpty else {
            throw EkranError("Nothing to set. Add at least one of --brightness, --contrast, --volume, --mute, --xdr, --input, --resolution, --rotation, --hdr, --underscan, --power or --preset.\nUsage: \(context.usage)")
        }
        operations.sort { $0.order < $1.order }
        return operations
    }

    private func set(_ context: Context) throws -> CommandResult {
        let selector = try Self.requireDisplay(context)
        let operations = try Self.parseSetOperations(context)
        let targets = try DisplaySelector.online(selector, allowAll: true)

        var lines: [String] = []
        var errors: [String] = []
        var results: [[String: Any]] = []
        for info in targets {
            var applied = header(info)
            for operation in operations {
                do {
                    let (line, key, value) = try apply(operation, to: info)
                    lines.append(line)
                    applied[key] = value
                } catch {
                    errors.append(message(error))
                }
            }
            results.append(applied)
        }
        return CommandResult(text: lines.joined(separator: "\n"),
                             json: ["ok": errors.isEmpty, "results": results, "errors": errors], errors: errors)
    }

    private func apply(_ operation: SetOperation, to info: DisplayInfo) throws -> (String, String, Any) {
        let state = AppState.shared
        let id = info.id
        let name = Displays.name(info)
        switch operation {
        case .brightness(let level):
            guard Displays.canControlBrightness(id) else { throw EkranError("Brightness can't be controlled on \(name).") }
            let value = level.resolve(current: Services.brightness.brightness(for: id))
            Services.brightness.setBrightness(value, for: id, animated: true)
            return ("Brightness of \(name) set to \(Format.percent(value))", "brightness", Format.percentNumber(value))

        case .contrast(let level):
            guard let current = state.control(id).contrast else { throw EkranError("\(name) does not support contrast control over DDC.") }
            let value = level.resolve(current: current)
            Services.brightness.setContrast(value, for: id)
            return ("Contrast of \(name) set to \(Format.percent(value))", "contrast", Format.percentNumber(value))

        case .volume(let level):
            guard let current = state.control(id).volume else { throw EkranError("\(name) does not support volume control over DDC.") }
            let value = level.resolve(current: current)
            Services.brightness.setVolume(value, for: id)
            return ("Volume of \(name) set to \(Format.percent(value))", "volume", Format.percentNumber(value))

        case .mute(let muted):
            try actions.setMuted(muted, for: id)
            return ("\(name) \(muted ? "muted" : "unmuted")", "muted", muted)

        case .xdr(let requested):
            let maxBoost = actions.maxXDRBoost(id)
            if requested < 0 || requested > 1.001 {
                guard SettingsStore.shared.displaySettings(for: info.key).xdrAllowed else {
                    throw EkranError("XDR brightness is turned off for \(name) in Ekran's display settings.")
                }
                guard maxBoost > 1.01 else { throw EkranError("\(name) does not support XDR brightness.") }
            }
            let factor = requested < 0 ? maxBoost : min(requested, max(1, maxBoost))
            Services.brightness.setXDRBoost(factor, for: id)
            if factor <= 1.001 { return ("XDR brightness turned off on \(name)", "xdr", 1.0) }
            let limited = requested > maxBoost + 0.001 ? " (the maximum for this display)" : ""
            return ("XDR boost of \(name) set to \(Format.boost(factor))\(limited)", "xdr", factor)

        case .input(let input):
            let value = try CommandValues.inputValue(input, for: info.key)
            let label = try actions.setInputSource(value, for: id)
            return ("Input of \(name) switched to \(label) (\(String(format: "0x%02X", value)))", "input", Int(value))

        case .power(let mode):
            try actions.setPowerMode(mode, for: id)
            return ("Power mode of \(name) set to \(mode.name)", "power", Self.powerToken(mode))

        case .underscan(let value):
            guard let range = Services.display.underscanRange(for: id) else { throw EkranError("\(name) does not support underscan.") }
            guard range.contains(value) else {
                throw EkranError("--underscan for \(name) must be from \(range.lowerBound) to \(range.upperBound).")
            }
            try Services.display.setUnderscan(value, for: id)
            return ("Underscan of \(name) set to \(value)", "underscan", value)

        case .preset(let raw):
            let preset = try referencePreset(raw, for: info)
            if preset.isActive { return ("\(name) already uses the reference preset “\(preset.name)”", "preset", preset.name) }
            try Services.display.activatePreset(preset.id, for: id)
            return ("Reference preset of \(name) set to “\(preset.name)”", "preset", preset.name)

        case .resolution(let request, let keep):
            return try applyResolution(request, keep: keep, to: info)

        case .rotation(let degrees):
            let result = try actions.rotate(id, to: degrees)
            return ("\(name) rotated to \(result)°", "rotation", result)

        case .hdr(let enabled):
            guard info.supportsHDR else { throw EkranError("\(name) does not support HDR.") }
            if info.isHDREnabled != enabled { try Services.display.setHDR(enabled, for: id) }
            return ("HDR \(enabled ? "enabled" : "disabled") on \(name)", "hdr", enabled)
        }
    }

    static func powerToken(_ mode: DDCPowerMode) -> String {
        switch mode {
        case .on: return "on"
        case .standby: return "standby"
        case .suspend: return "suspend"
        case .off: return "off"
        case .hardOff: return "hardoff"
        }
    }

    /// A reference preset by number (DisplayPresetInfo.id) or name (exact, then partial).
    func referencePreset(_ raw: String, for info: DisplayInfo) throws -> DisplayPresetInfo {
        let name = Displays.name(info)
        let list = Services.display.presets(for: info.id)
        guard !list.isEmpty else { throw EkranError("\(name) has no reference presets.") }
        let available = list.map { "\($0.id): \($0.name)" }.joined(separator: ", ")
        var match: DisplayPresetInfo?
        if let number = Int(raw) {
            match = list.first { $0.id == number }
        } else {
            let exact = list.filter { $0.name.caseInsensitiveCompare(raw) == .orderedSame }
            let partial = exact.isEmpty ? list.filter { $0.name.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil } : exact
            if partial.count > 1 {
                throw EkranError("“\(raw)” matches several reference presets of \(name): \(partial.map { "\($0.id): \($0.name)" }.joined(separator: ", ")). Use the number instead.")
            }
            match = partial.first
        }
        guard let preset = match else { throw EkranError("\(name) has no reference preset “\(raw)”. Available: \(available).") }
        guard preset.isValid else { throw EkranError("The reference preset “\(preset.name)” can't be used on \(name) right now.") }
        return preset
    }

    /// What `set --resolution` works on for `info`: the display the user sees (AppState.modeTarget: the display itself,
    /// or its HiDPI helper while HiDPI mirroring is active), its modes, and the mode `request` selects (nil = none).
    struct ResolutionChoice {
        let target: DisplayID
        let modes: [DisplayMode]
        let current: DisplayMode?
        let mode: DisplayMode?
    }

    func resolutionChoice(_ request: ModeTools.ResolutionRequest, for info: DisplayInfo) -> ResolutionChoice {
        let target = AppState.shared.modeTarget(for: info.id)
        let modes = Services.display.modes(for: target, includeHidden: true)
        let current = Services.display.currentMode(for: target)
        var wanted = request
        // With HiDPI mirroring the size is a "looks like" size: a low-resolution mode of the helper would look blurry.
        if target != info.id { wanted.hiDPI = true }
        return ResolutionChoice(target: target, modes: modes, current: current,
                                mode: ModeTools.bestMode(for: wanted, in: modes, current: current))
    }

    private func applyResolution(_ request: ModeTools.ResolutionRequest, keep: Bool, to info: DisplayInfo) throws -> (String, String, Any) {
        let state = AppState.shared
        let id = info.id
        let name = Displays.name(info)
        let choice = resolutionChoice(request, for: info)
        let target = choice.target
        let modes = choice.modes
        let current = choice.current
        guard let mode = choice.mode else {
            if target != id, Displays.isHiDPIActive(id) {
                // HiDPI mirroring: the helper screen is switched or rebuilt for the new "looks like" size.
                try Displays.setHiDPISize(width: request.width, height: request.height, refreshRate: request.refreshRate, for: id)
                return ("Switching the HiDPI resolution of \(name) to \(request.width)×\(request.height)…", "resolution",
                        ["width": request.width, "height": request.height, "hiDPI": true] as [String: Any])
            }
            let sameSize = modes.filter { $0.width == request.width && $0.height == request.height }
            if !sameSize.isEmpty, let rate = request.refreshRate {
                let rates = ModeTools.refreshRates(width: request.width, height: request.height, in: modes)
                throw EkranError("\(name) has no \(request.width)×\(request.height) mode at \(CommandValues.number(rate)) Hz. Available: \(rates.joined(separator: ", ")).")
            }
            if !sameSize.isEmpty, request.hiDPI == true {
                throw EkranError("\(name) has no HiDPI \(request.width)×\(request.height) mode. Try `ekran hidpi on --display=\(info.id)` first.")
            }
            throw EkranError("\(name) has no \(request.label) mode. Available resolutions include: \(ModeTools.sampleSizes(modes)) (h = HiDPI).")
        }
        let modeJSON = CommandOutput.modeJSON(mode)
        let waiting = state.pendingModeChanges[target]
        if let current, current == mode {
            if let waiting, waiting.applied.matches(mode) {
                if keep {
                    Services.display.confirmPendingMode(for: target)
                    return ("Kept \(Format.mode(mode)) on \(name)", "resolution", modeJSON)
                }
                return ("\(name) already uses \(Format.mode(mode)), waiting for confirmation. Keep it with: ekran confirm --display=\(id)",
                        "resolution", modeJSON)
            }
            if keep {
                // Chosen for good although already current: the display service still records the choice (a safe mode
                // becomes the protected mode, a risky one clears an older protected mode) and drops a leftover
                // unconfirmed-mode record, so neither undoes this later.
                try Services.display.setMode(mode, for: target, confirmation: .never)
                return ("\(name) already uses \(Format.mode(mode)); kept", "resolution", modeJSON)
            }
            return ("\(name) already uses \(Format.mode(mode))", "resolution", modeJSON)
        }
        try Services.display.setMode(mode, for: target, confirmation: keep ? .never : .automatic)
        if let pending = state.pendingModeChanges[target], pending.applied.matches(mode) {
            let seconds = Int(ModeConfirmation.timeout)
            return ("Resolution of \(name) set to \(Format.mode(mode)) for \(seconds) seconds: it is reverted unless you keep it with "
                        + "'ekran confirm --display=\(id)' (or set it with --keep).", "resolution", modeJSON)
        }
        return ("Resolution of \(name) set to \(Format.mode(mode))", "resolution", modeJSON)
    }

    // MARK: confirm / revert

    /// Keeps (`keep`) or reverts resolution changes waiting for confirmation.
    private func resolvePending(_ context: Context, keep: Bool) throws -> CommandResult {
        let state = AppState.shared
        var targets: [(info: DisplayInfo, pending: PendingModeChange)] = []
        if let selector = context.option("display") {
            for info in try DisplaySelector.online(selector, allowAll: true) {
                if let pending = CommandOutput.pendingChange(info) { targets.append((info, pending)) }
            }
        } else {
            for pending in state.pendingModeChanges.values.sorted(by: { $0.deadline < $1.deadline }) {
                guard let info = state.display(Displays.physical(for: pending.displayID)) ?? state.display(pending.displayID) else { continue }
                targets.append((info, pending))
            }
        }
        let key = keep ? "kept" : "reverted"
        guard !targets.isEmpty else {
            return CommandResult(text: "No resolution change is waiting for confirmation.", json: [key: [Any]()])
        }
        var lines: [String] = []
        var items: [[String: Any]] = []
        for (info, pending) in targets {
            let name = Displays.name(info)
            if keep {
                Services.display.confirmPendingMode(for: pending.displayID)
                lines.append("Kept \(pending.applied.label) on \(name)")
            } else {
                Services.display.revertPendingMode(for: pending.displayID)
                lines.append("Reverted \(name) to \(pending.previous?.label ?? "its previous resolution")")
            }
            var item = header(info)
            item["resolution"] = CommandOutput.specJSON(keep ? pending.applied : (pending.previous ?? pending.applied))
            items.append(item)
        }
        return CommandResult(text: lines.joined(separator: "\n"), json: [key: items])
    }

    // MARK: toggle

    static let features = ["hidpi", "pip", "xdr", "hdr", "blackout", "mute"]

    private func toggle(_ context: Context) throws -> CommandResult {
        guard let feature = context.subcommand else {
            throw EkranError("Missing toggle feature. Use \(Self.orList(Self.features)).\nUsage: \(context.usage)")
        }
        let targets = try DisplaySelector.online(context.option("display") ?? "main", allowAll: true)
        var lines: [String] = []
        var errors: [String] = []
        var results: [[String: Any]] = []
        for info in targets {
            let name = Displays.name(info)
            let id = info.id
            do {
                let enabled: Bool
                switch feature {
                case "hidpi":
                    enabled = try actions.toggleHiDPI(id)
                    // Enabling finishes asynchronously; the virtual screen service reports setup failures.
                    lines.append(enabled ? "Enabling HiDPI mirroring on \(name)…" : "HiDPI mirroring disabled on \(name)")
                case "pip":
                    if !Displays.hasDisplayPIP(id) { try requireScreenRecording() }
                    // Report what the stream service actually did, not the opposite of what was running before.
                    switch actions.togglePIP(id) {
                    case .started: enabled = true
                    case .stopped: enabled = false
                    case .failed: throw EkranError("Could not start Picture in Picture of \(name).")
                    }
                    lines.append("Picture in Picture \(enabled ? "started" : "stopped") for \(name)")
                case "xdr":
                    enabled = try actions.toggleXDR(id)
                    lines.append("XDR brightness \(enabled ? "on" : "off") for \(name)")
                case "hdr":
                    enabled = try actions.toggleHDR(id)
                    lines.append("HDR \(enabled ? "enabled" : "disabled") on \(name)")
                case "blackout":
                    enabled = try actions.toggleBlackout(id)
                    lines.append("Blackout \(enabled ? "on" : "off") for \(name)")
                default: // mute
                    enabled = try actions.toggleMute(id)
                    lines.append("\(name) \(enabled ? "muted" : "unmuted")")
                }
                var item = header(info)
                item[feature] = enabled
                results.append(item)
            } catch {
                errors.append(message(error))
            }
        }
        return CommandResult(text: lines.joined(separator: "\n"), json: ["ok": errors.isEmpty, "results": results, "errors": errors],
                             errors: errors)
    }

    // MARK: connect / disconnect / reconnect

    private func connect(_ context: Context) throws -> CommandResult {
        let selector = try requireDisplay(context)
        switch try DisplaySelector.match(selector, allowAll: false) {
        case .disconnected(let d):
            try Services.display.reconnect(d.id)
            return CommandResult(text: "Reconnecting \(d.name)…",
                                 json: ["reconnecting": [["id": Int(d.id), "name": d.name, "key": d.key.rawValue]]])
        case .online(let list):
            let info = list[0]
            return CommandResult(text: "\(Displays.name(info)) is already connected.", json: ["alreadyConnected": header(info)])
        }
    }

    private func disconnect(_ context: Context) throws -> CommandResult {
        let selector = try requireDisplay(context)
        switch try DisplaySelector.match(selector, allowAll: false) {
        case .disconnected(let d):
            return CommandResult(text: "\(d.name) is already disconnected.", json: ["alreadyDisconnected": ["id": Int(d.id), "name": d.name]])
        case .online(let list):
            let info = list[0]
            // Ekran's own virtual screens are disconnected through the virtual screen service.
            let virtualConfig = AppState.shared.isOwnVirtualScreen(info.id) ? Services.virtualScreens.config(forDisplay: info.id) : nil
            // Synchronous: checks the shared rule first and throws when the display could not be disconnected.
            let name = try actions.disconnect(info.id)
            let again = virtualConfig.map { "ekran virtual connect --id=\($0.id.uuidString)" } ?? "ekran connect --display=\(info.id)"
            return CommandResult(text: "Disconnected \(name). Connect it again with: \(again)", json: ["disconnected": header(info)])
        }
    }

    private func reconnect(_ context: Context) throws -> CommandResult {
        if context.option("display") != nil { return try connect(context) }
        let list = AppState.shared.disconnectedDisplays
        guard !list.isEmpty else { return CommandResult(text: "No displays are disconnected.", json: ["reconnecting": [Any]()]) }
        Services.display.reconnectAll()
        return CommandResult(text: "Reconnecting \(Format.list(list.map(\.name)))…",
                             json: ["reconnecting": list.map { ["id": Int($0.id), "name": $0.name, "key": $0.key.rawValue] }])
    }

    // MARK: main / mirror / rotate / hidpi

    private func main(_ context: Context) throws -> CommandResult {
        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)
        if Displays.mainInfo?.id == Displays.arrangementMember(for: info.id) {
            return CommandResult(text: "\(name) is already the main display.", json: ["main": header(info)])
        }
        try actions.setMain(info.id)
        return CommandResult(text: "\(name) is now the main display.", json: ["main": header(info)])
    }

    private func mirror(_ context: Context) throws -> CommandResult {
        let state = AppState.shared
        let info = try DisplaySelector.single(try requireDisplay(context))
        let name = Displays.name(info)

        if let of = context.option("of"), !["none", "off", "stop", "false"].contains(of.trimmed.lowercased()) {
            let master = try DisplaySelector.single(of)
            guard master.id != info.id else { throw EkranError("A display can't mirror itself.") }
            if state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id) {
                throw EkranError("\(name) uses HiDPI mirroring. Turn it off first with: ekran hidpi off --display=\(info.id)")
            }
            let masterID = Displays.arrangementMember(for: master.id)
            if info.mirrorMaster == masterID {
                return CommandResult(text: "\(name) already mirrors \(Displays.name(master)).", json: ["mirror": header(info), "of": header(master)])
            }
            try Services.display.mirror(info.id, of: masterID)
            protection.noteUserChange()
            return CommandResult(text: "\(name) now mirrors \(Displays.name(master)).", json: ["mirror": header(info), "of": header(master)])
        }

        // Stop mirroring.
        if Displays.isRegularMirror(info), let master = info.mirrorMaster {
            let masterName = Displays.name(Displays.physical(for: master))
            try Services.display.mirror(info.id, of: nil)
            protection.noteUserChange()
            return CommandResult(text: "\(name) no longer mirrors \(masterName).", json: ["stopped": [header(info)]])
        }
        let member = Displays.arrangementMember(for: info.id)
        let mirrors = state.displays.filter { $0.id != info.id && $0.mirrorMaster == member && !Displays.isHelper($0.id) }
        if !mirrors.isEmpty {
            for mirrorInfo in mirrors { try Services.display.mirror(mirrorInfo.id, of: nil) }
            protection.noteUserChange()
            return CommandResult(text: "Stopped mirroring \(name) on \(Format.list(mirrors.map { Displays.name($0) })).",
                                 json: ["stopped": mirrors.map { header($0) }])
        }
        return CommandResult(text: "\(name) is not mirroring any display.", json: ["stopped": [Any]()])
    }

    private static func parseRotateDegrees(_ context: Context) throws -> Int? {
        try context.positional(0).map { try CommandValues.rotation($0, option: nil) }
    }

    private func rotate(_ context: Context) throws -> CommandResult {
        let info = try DisplaySelector.single(try Self.requireDisplay(context))
        let degrees = try Self.parseRotateDegrees(context)
        let result = try actions.rotate(info.id, to: degrees)
        var item = header(info)
        item["rotation"] = result
        return CommandResult(text: "\(Displays.name(info)) rotated to \(result)°", json: item)
    }

    private static func parseHiDPIResolution(_ context: Context) throws -> ModeTools.ResolutionRequest? {
        guard let raw = context.option("resolution") else { return nil }
        guard let parsed = ModeTools.parseResolution(raw) else {
            throw EkranError("--resolution must look like 1920x1080 (the “looks like” size in points).")
        }
        return parsed
    }

    private func hidpi(_ context: Context) throws -> CommandResult {
        let info = try DisplaySelector.single(context.option("display") ?? "main")
        let name = Displays.name(info)
        let size = try Self.parseHiDPIResolution(context)
        let active = Services.virtualScreens.hiDPIMirrorHelper(for: info.id) != nil
            || AppState.shared.pendingHiDPISetups.contains(info.id)
        let enable: Bool
        switch context.subcommand {
        case "on": enable = true
        case "off": enable = false
        // A size means "HiDPI at this size", whether it is on already or not.
        default: enable = size != nil || !active
        }
        var item = header(info)
        item["hidpi"] = enable

        if enable {
            if active {
                guard let size else {
                    return CommandResult(text: "HiDPI mirroring is already on for \(name).", json: item)
                }
                if try Displays.setHiDPISize(width: size.width, height: size.height, refreshRate: size.refreshRate, for: info.id) {
                    return CommandResult(text: "HiDPI resolution of \(name) set to \(size.width)×\(size.height).", json: item)
                }
                return CommandResult(text: "Switching the HiDPI resolution of \(name) to \(size.width)×\(size.height)…", json: item)
            }
            try actions.enableHiDPI(info.id, width: size?.width, height: size?.height)
            let suffix = size.map { " (looks like \($0.width)×\($0.height))" } ?? ""
            // Setup finishes asynchronously; the virtual screen service reports failures.
            return CommandResult(text: "Enabling HiDPI mirroring on \(name)\(suffix)…", json: item)
        }
        guard active else { return CommandResult(text: "HiDPI mirroring is already off for \(name).", json: item) }
        Services.virtualScreens.disableHiDPIMirror(for: info.id)
        return CommandResult(text: "HiDPI mirroring disabled on \(name).", json: item)
    }

    // MARK: identify / settings / menu / quit

    private func identify(_ context: Context) -> CommandResult {
        Services.display.identifyDisplays(duration: 3)
        return CommandResult(text: "Showing display names for 3 seconds.", json: ["identify": true])
    }

    private static func parseSettingsTab(_ context: Context) throws -> SettingsTab? {
        guard let raw = context.option("tab") else { return nil }
        guard let parsed = CommandValues.settingsTab(raw) else {
            throw EkranError("Unknown settings tab “\(raw)”. Tabs: \(SettingsTab.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return parsed
    }

    private func settings(_ context: Context) throws -> CommandResult {
        let tab = try Self.parseSettingsTab(context)
        var key: DisplayKey?
        if let selector = context.option("display") {
            guard Displays.servicesReady else { throw EkranError("Ekran is still starting up. Try again in a moment.") }
            switch try DisplaySelector.match(selector, allowAll: false) {
            case .online(let list): key = list.first?.key
            case .disconnected(let d): key = d.key
            }
        }
        guard let ui = Services.ui else { throw EkranError("The settings window is not available yet.") }
        ui.openSettings(tab: tab, display: key)
        let shownTab: SettingsTab? = tab ?? (key != nil ? .displays : nil)
        let text = shownTab.map { "Opened \($0.title) settings." } ?? "Opened settings."
        return CommandResult(text: text, json: ["tab": shownTab.map { $0.rawValue as Any } ?? NSNull()])
    }

    private func menu(_ context: Context) throws -> CommandResult {
        guard let ui = Services.ui else { throw EkranError("The Ekran menu is not available yet.") }
        ui.showMenu()
        return CommandResult(text: "Opened the Ekran menu.", json: ["menu": true])
    }

    private func quit(_ context: Context) throws -> CommandResult {
        guard Services.ui != nil else { throw EkranError("Ekran can't quit right now.") }
        // Leave time for the reply to reach the CLI before terminating.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Log.info(automationLog, "Quitting on command")
            Services.ui?.quit()
        }
        return CommandResult(text: "Quitting Ekran…", json: ["quit": true])
    }
}

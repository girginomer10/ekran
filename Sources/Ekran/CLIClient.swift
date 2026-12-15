import AppKit
import CryptoKit
import EkranCore
import EkranAutomation

/// `ekran <verb> [args] [--key=value]`: sends the command to the running Ekran over the sealed command bridge
/// (`CommandBridge`), prints the reply and exits with 0 (ok), 1 (the command failed), 2 (Ekran could not be reached,
/// did not answer, quit or restarted before answering, or did not finish quitting) or 64 (usage error). Malformed
/// commands are rejected here, before anything is sent. Starts Ekran first when it is not running and the command
/// needs it.
enum CLIClient {
    enum ExitCode {
        static let ok: Int32 = 0
        static let failed: Int32 = 1
        static let unreachable: Int32 = 2
        static let usage: Int32 = 64
    }

    /// Same text as `ekran help` in the running app (single source of truth in EkranAutomation).
    static var usage: String { CommandHelp.usage }

    /// True when this process was started through a symlink to the bundle executable (the installed `ekran` tool).
    static var isInstalledToolInvocation: Bool {
        guard let path = Bundle.main.executablePath else { return false }
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    /// The Ekran.app this executable belongs to (following the installed symlink), else the copy LaunchServices knows.
    static var appBundleURL: URL? {
        // Not CommandLine.arguments[0]: shells pass the bare command name for tools found through PATH.
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if app.pathExtension == "app" { return app }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: EkranApp.bundleIdentifier)
    }

    /// Version and build read from the resolved app bundle's Info.plist (not `Bundle.main`, which has no Info.plist
    /// when invoked via the `/usr/local/bin/ekran` symlink).
    static var appVersion: (version: String, build: String) {
        let bundle = appBundleURL.flatMap { Bundle(url: $0) } ?? Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? EkranApp.version
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? EkranApp.build
        return (version, build)
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message.hasSuffix("\n") ? message : message + "\n").utf8))
    }

    /// Reports a local error (exit 2 or 64) consistently with the app's executor: when `--json` is set, writes
    /// `{"ok": false, "error": ...}` to stdout as well as the human-readable error to stderr.
    static func failLocal(_ message: String, json: Bool, code: Int32) -> Int32 {
        if json { print(jsonString(["ok": false, "error": message])) }
        printError(code == ExitCode.usage ? "Error: \(message)" : message)
        return code
    }

    /// True when raw CLI arguments include a truthy `--json` flag (used for flag-only errors before `CommandRequest.parse`).
    static func wantsJSON(arguments: [String]) -> Bool {
        var result = false
        for arg in arguments {
            let isFlag = arg.hasPrefix("--") || (arg.hasPrefix("-") && arg.count > 1 && arg.dropFirst().first?.isLetter == true)
            guard isFlag else { continue }
            let body = arg.drop(while: { $0 == "-" })
            if let eq = body.firstIndex(of: "=") {
                if String(body[..<eq]).lowercased() == "json" {
                    result = CommandHelp.isTruthyFlagValue(String(body[body.index(after: eq)...]))
                }
            } else if String(body).lowercased() == "json" {
                result = true
            }
        }
        return result
    }

    // MARK: - Running a command

    static func run(_ request: CommandRequest) -> Int32 {
        let json = wantsJSON(request)
        // Usage errors are answered here: nothing is sent, and Ekran is never started just to report a typo.
        if let problem = CommandHelp.problem(with: request) {
            return failLocal(problem, json: json, code: ExitCode.usage)
        }

        let inbox = ResponseInbox()
        defer { inbox.invalidate() }

        // The primary Ekran process the request is meant for, resolved from `instance.lock` so hand-off duplicates are
        // never mistaken for the app. The app replaces its key at every launch (CommandBridge.rotateKey), and the
        // request is re-sealed only for this same process, so a restart can never make the command run twice.
        var targetPID: pid_t?
        var launchedApp = false
        var lockSeen = false
        switch InstanceLock.lockStatus() {
        case .held(let pid):
            targetPID = pid
            lockSeen = true
        case .notHeld:
            if let answer = answerWithoutApp(request, json: json) {
                print(answer)
                return ExitCode.ok
            }
            let launched = launchApp()
            guard let pid = launched.pid else {
                return failLocal(launched.error ?? "Ekran is not running and could not be started.",
                                 json: json, code: ExitCode.unreachable)
            }
            targetPID = pid
            launchedApp = true
        case .unavailable:
            if let oldest = oldestRunningApplication(in: otherRunningApplications()) {
                targetPID = oldest.processIdentifier
            } else {
                if let answer = answerWithoutApp(request, json: json) {
                    print(answer)
                    return ExitCode.ok
                }
                let launched = launchApp()
                guard let pid = launched.pid else {
                    return failLocal(launched.error ?? "Ekran is not running and could not be started.",
                                     json: json, code: ExitCode.unreachable)
                }
                targetPID = pid
                launchedApp = true
            }
        }

        let start = Date()
        let deadline = start.addingTimeInterval(launchedApp ? 45 : 60)
        let center = DistributedNotificationCenter.default()
        var key = CommandBridge.loadKey()
        var sealed: String?
        var posted = false
        var lastPost = Date.distantPast
        var lastLivenessCheck = start
        var keyCheckRequested = false
        var instanceSeen = !launchedApp

        while Date() < deadline {
            // If `instance.lock` was momentarily mid-write at startup, resolve the primary PID before posting.
            guard let pid = targetPID else {
                switch InstanceLock.lockStatus() {
                case .held(let resolved?):
                    targetPID = resolved
                    lockSeen = true
                    instanceSeen = true
                case .held(nil):
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                case .notHeld:
                    return failLocal("Ekran quit before answering.", json: json, code: ExitCode.unreachable)
                case .unavailable:
                    if let oldest = oldestRunningApplication(in: otherRunningApplications()) {
                        targetPID = oldest.processIdentifier
                        instanceSeen = true
                    } else {
                        return failLocal("Ekran quit before answering.", json: json, code: ExitCode.unreachable)
                    }
                }
                continue
            }

            if Date().timeIntervalSince(lastPost) >= 1.5 {
                var deferPost = false
                // Re-read the key: Ekran replaces it when its command bridge starts (and re-creates a deleted one).
                if let current = CommandBridge.loadKey() {
                    if key.map({ !same($0, current) }) ?? true {
                        // A new key from ANOTHER process means the instance the request was sent to is gone, and it may
                        // have run the command first. From the same process it means its bridge came up after the
                        // request was sealed, so it could not open it: re-seal and send again.
                        if posted {
                            switch checkInstance(targetPID: pid, lockSeen: lockSeen) {
                            case .same(_, let fromLock):
                                if fromLock { lockSeen = true }
                            case .pending:
                                // Lock holder is mid-writing its PID; decide on the next tick.
                                deferPost = true
                            case .different, .absent:
                                return restartedBeforeAnswering(json: json)
                            }
                        }
                        if !deferPost {
                            key = current
                            sealed = nil
                        }
                    }
                } else if !launchedApp, !keyCheckRequested {
                    center.postNotificationName(CommandBridge.keyCheckNotification, object: nil, userInfo: nil,
                                                deliverImmediately: true)
                    keyCheckRequested = true
                }
                if !deferPost {
                    if let key {
                        if sealed == nil { sealed = CommandBridge.sealRequest(request, key: key) }
                        // Re-posting the same request is safe: within one launch the app runs each request id once and
                        // answers repeats from its cache. It covers an app that is still starting (bridge not listening yet).
                        if let sealed {
                            center.postNotificationName(CommandBridge.requestNotification, object: sealed, userInfo: nil,
                                                        deliverImmediately: true)
                            posted = true
                        }
                    }
                    lastPost = Date()
                }
            }

            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))

            if let key {
                for raw in inbox.drain() {
                    guard let response = CommandBridge.openResponse(raw, key: key), response.id == request.id else { continue }
                    if response.ok, isQuit(request) {
                        return finishQuit(response, pid: pid, json: json)
                    }
                    output(response)
                    return response.ok ? ExitCode.ok : ExitCode.failed
                }
            }

            if Date().timeIntervalSince(lastLivenessCheck) >= 1 {
                switch checkInstance(targetPID: pid, lockSeen: lockSeen) {
                case .same(_, let fromLock):
                    lastLivenessCheck = Date()
                    instanceSeen = true
                    if fromLock { lockSeen = true }
                case .different(let otherPID, let fromLock):
                    lastLivenessCheck = Date()
                    instanceSeen = true
                    if fromLock { lockSeen = true }
                    // A different primary Ekran process: the one the request was sent to has quit.
                    if posted { return restartedBeforeAnswering(json: json) }
                    targetPID = otherPID
                case .pending:
                    // Lock is held while the PID is mid-write; re-check on the next tick without advancing the interval.
                    instanceSeen = true
                    lockSeen = true
                case .absent:
                    lastLivenessCheck = Date()
                    if instanceSeen || Date().timeIntervalSince(start) > 15 {
                        return failLocal(launchedApp ? "Ekran quit while starting." : "Ekran quit before answering.",
                                         json: json, code: ExitCode.unreachable)
                    }
                }
            }
        }

        if key == nil {
            return failLocal("Could not read Ekran's command-line key (\(CommandBridge.keyFileURL.path)). Quit and reopen Ekran, then try again.",
                             json: json, code: ExitCode.unreachable)
        }
        if launchedApp {
            return failLocal("Ekran was started but did not answer within 45 seconds.", json: json, code: ExitCode.unreachable)
        }
        return failLocal("Ekran is running but did not answer within 60 seconds (it may be busy, for example showing a dialog). The command may still run.",
                         json: json, code: ExitCode.unreachable)
    }

    private static func output(_ response: CommandResponse) {
        if !response.output.isEmpty { print(response.output) }
        if let error = response.error, !error.isEmpty { printError("Error: \(error)") }
    }

    private static func restartedBeforeAnswering(json: Bool) -> Int32 {
        failLocal("Ekran restarted before answering; the command may or may not have run.",
                  json: json, code: ExitCode.unreachable)
    }

    private static func isQuit(_ request: CommandRequest) -> Bool {
        request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "quit"
    }

    /// `quit`: Ekran answers first and terminates 0.5 s later, after stopping its services (reverting unconfirmed
    /// modes, reconnecting displays, restoring gamma). The command returns once that process has exited, so a script
    /// can start Ekran again right away (`ekran quit && open -a Ekran`) instead of reaching the instance that is still
    /// quitting. Exit 2 when it is still running after 20 seconds (a dialog Ekran is showing holds off termination);
    /// the JSON answer is printed only once it has exited, so `{"quit": true}` always means it is gone.
    private static func finishQuit(_ response: CommandResponse, pid: pid_t, json: Bool) -> Int32 {
        if !json { output(response) }
        guard waitForExit(of: pid) else {
            return failLocal("Ekran did not finish quitting within 20 seconds (it may be showing a dialog).",
                             json: json, code: ExitCode.unreachable)
        }
        if json { output(response) }
        return ExitCode.ok
    }

    /// Waits until `pid` has exited (up to `timeout`). False when it is still running at the deadline.
    private static func waitForExit(of pid: pid_t, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if hasExited(pid) { return true }
            // The kernel releases `instance.lock` when the process exits; a new Ekran may already hold it.
            switch InstanceLock.lockStatus() {
            case .notHeld:
                return true
            case .held(let holder?) where holder != pid:
                return true
            case .held, .unavailable:
                break
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return false
    }

    /// True once `pid` has exited, including a zombie its parent has not reaped yet (an Ekran started from a shell),
    /// which still answers `kill(pid, 0)`.
    private static func hasExited(_ pid: pid_t) -> Bool {
        if kill(pid, 0) != 0 { return errno == ESRCH }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        return info.kp_proc.p_stat == CChar(SZOMB)
    }

    /// The answer for a command that needs no Ekran when none is running (nil: Ekran has to handle it). Answering
    /// these locally keeps `ekran quit` in a script from starting Ekran, with all its launch work, only to quit it.
    private static func answerWithoutApp(_ request: CommandRequest, json: Bool) -> String? {
        switch request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "quit":
            return json ? jsonString(["quit": false, "running": false]) : "Ekran is not running."
        case "confirm":
            // Tentative resolution changes never outlive the app: they are reverted when it quits.
            return json ? jsonString(["kept": [Any]()]) : "No resolution change is waiting for confirmation."
        case "revert":
            return json ? jsonString(["reverted": [Any]()]) : "No resolution change is waiting for confirmation."
        default:
            return nil
        }
    }

    /// --json applies to every answer, including the ones given here (same rule as the app's executor).
    private static func wantsJSON(_ request: CommandRequest) -> Bool {
        guard let value = request.options.first(where: { $0.key.lowercased() == "json" })?.value else { return false }
        return CommandHelp.isTruthyFlagValue(value)
    }

    /// Same formatting as the app's JSON output.
    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private enum InstanceCheck {
        case same(pid: pid_t, fromLock: Bool)
        case different(pid: pid_t, fromLock: Bool)
        case pending
        case absent
    }

    /// Checks whether `targetPID` is still the primary Ekran instance, preferring `instance.lock` over LaunchServices
    /// so a hand-off duplicate staying alive for 2 s can never trigger a false restart abort. Falls back to
    /// `NSRunningApplication` membership (never `.first`) only during cold startup before the lock is acquired or when
    /// the lock file is unavailable.
    private static func checkInstance(targetPID: pid_t, lockSeen: Bool) -> InstanceCheck {
        switch InstanceLock.lockStatus() {
        case .held(let pid?):
            return pid == targetPID ? .same(pid: pid, fromLock: true) : .different(pid: pid, fromLock: true)
        case .held(nil):
            return .pending
        case .notHeld:
            guard !lockSeen else { return .absent }
            return checkRunningApplications(targetPID: targetPID)
        case .unavailable:
            return checkRunningApplications(targetPID: targetPID)
        }
    }

    private static func checkRunningApplications(targetPID: pid_t) -> InstanceCheck {
        let others = otherRunningApplications()
        if others.contains(where: { $0.processIdentifier == targetPID }) {
            return .same(pid: targetPID, fromLock: false)
        }
        if let oldest = oldestRunningApplication(in: others) {
            return .different(pid: oldest.processIdentifier, fromLock: false)
        }
        return .absent
    }

    private static func otherRunningApplications() -> [NSRunningApplication] {
        let selfPID = getpid()
        return NSRunningApplication.runningApplications(withBundleIdentifier: EkranApp.bundleIdentifier)
            .filter { $0.processIdentifier != selfPID && !$0.isTerminated }
    }

    /// Picks the oldest non-terminated instance (same tie-breaker as `InstanceLock.fallbackCheck`), never `.first`.
    private static func oldestRunningApplication(in apps: [NSRunningApplication]) -> NSRunningApplication? {
        apps.min { a, b in
            switch (a.launchDate, b.launchDate) {
            case let (da?, db?) where da != db: return da < db
            default: return a.processIdentifier < b.processIdentifier
            }
        }
    }

    /// Starts Ekran in the background; its process id, or an error description when it could not be started within 15 seconds.
    private static func launchApp() -> (pid: pid_t?, error: String?) {
        guard let app = appBundleURL else { return (nil, nil) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = []
        var finished = false
        var launchedPID: pid_t?
        var launchError: String?
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { running, error in
            DispatchQueue.main.async {
                launchedPID = running?.processIdentifier
                if let error { launchError = "Could not start Ekran: \(error.localizedDescription)" }
                finished = true
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while !finished && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return (launchedPID, launchError)
    }

    private static func same(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        a.withUnsafeBytes { Data($0) } == b.withUnsafeBytes { Data($0) }
    }

    /// Collects sealed responses for the whole run. Registered once, so a late answer to an earlier post still counts.
    private final class ResponseInbox {
        private var observer: NSObjectProtocol?
        private var received: [String] = []

        init() {
            observer = DistributedNotificationCenter.default().addObserver(
                forName: CommandBridge.responseNotification, object: nil, queue: nil
            ) { [weak self] notification in
                guard let sealed = notification.object as? String else { return }
                self?.received.append(sealed)
            }
        }

        func drain() -> [String] {
            defer { received.removeAll() }
            return received
        }

        func invalidate() {
            if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
            observer = nil
        }
    }
}

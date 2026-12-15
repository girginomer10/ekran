import AppKit
import EkranCore
import EkranAutomation

// Ekran is both the menu bar app and its own command-line tool:
//   • `ekran <verb> …` (the installed /usr/local/bin/ekran symlink, or the bundle executable with arguments) talks to
//     the running app through the sealed command bridge (CLIClient) and exits. `help` and `version` answer locally.
//   • Launched by LaunchServices / Finder / a login item, or the bundle executable without arguments → menu bar app.

/// Command-line arguments without the ones macOS / Xcode add to app launches (-psn_…, -NS… / -Apple… with a value).
func filteredArguments() -> [String] {
    var result: [String] = []
    var skipNextValue = false
    for arg in CommandLine.arguments.dropFirst() {
        if skipNextValue {
            skipNextValue = false
            if !arg.hasPrefix("-") { continue }
        }
        if arg.hasPrefix("-psn_") { continue }
        if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
            skipNextValue = true
            continue
        }
        result.append(arg)
    }
    return result
}

let cliArguments = filteredArguments()
if let request = CommandRequest.parse(arguments: cliArguments) {
    let appVersion = CLIClient.appVersion
    if let answer = CommandHelp.localResponse(for: request, version: appVersion.version, build: appVersion.build) {
        if !answer.output.isEmpty { print(answer.output) }
        if let error = answer.error, !error.isEmpty { CLIClient.printError("Error: \(error)") }
        exit(answer.ok ? CLIClient.ExitCode.ok : CLIClient.ExitCode.usage)
    }
    exit(CLIClient.run(request))
}
if !cliArguments.isEmpty {
    let message = "Unrecognized arguments: \(cliArguments.joined(separator: " "))"
    if CLIClient.wantsJSON(arguments: cliArguments) {
        exit(CLIClient.failLocal(message, json: true, code: CLIClient.ExitCode.usage))
    }
    CLIClient.printError("\(message)\n\n\(CLIClient.usage)")
    exit(CLIClient.ExitCode.usage)
}
if CLIClient.isInstalledToolInvocation {
    // `ekran` on its own in a terminal: show the usage instead of starting a second app attached to the shell.
    print(CLIClient.usage)
    exit(CLIClient.ExitCode.ok)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

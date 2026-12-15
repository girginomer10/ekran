import Foundation
import EkranCore

/// Runs shell commands as root through the standard macOS administrator prompt
/// (`do shell script … with administrator privileges`).
///
/// The script runs in an `osascript` process started from a background queue, so the main thread keeps running
/// while the password prompt is open (NSAppleScript would have to run on the main thread and block it until the
/// prompt is answered). Only one request runs at a time.
enum PrivilegedShell {
    private static let queue = DispatchQueue(label: "app.ekran.automation.privileged", qos: .userInitiated)
    /// Main thread only.
    private static var isBusy = false

    /// Quotes a string for /bin/sh (single quotes, embedded quotes escaped).
    static func shellQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quotes a string as an AppleScript string literal.
    static func appleScriptString(_ string: String) -> String {
        "\"" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Runs `command` with /bin/sh as root once the user authenticated. Call on the main thread; `completion` runs on
    /// the main thread with success, `EkranError.cancelled` when the user dismissed the prompt, or an EkranError
    /// carrying the command's error message.
    static func run(_ command: String, prompt: String, completion: @escaping (Result<Void, EkranError>) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { run(command, prompt: prompt, completion: completion) }
            return
        }
        guard !isBusy else {
            let error = EkranError("Ekran is already waiting for an administrator password. Finish or cancel that request first.")
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }
        isBusy = true
        let source = "do shell script \(appleScriptString(command)) with prompt \(appleScriptString(prompt)) with administrator privileges"
        Log.info(automationLog, "Requesting administrator privileges: \(prompt)")
        queue.async {
            let result = execute(source)
            DispatchQueue.main.async {
                isBusy = false
                completion(result)
            }
        }
    }

    /// Background queue: runs the AppleScript in osascript and maps its exit status / error output.
    private static func execute(_ source: String) -> Result<Void, EkranError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            Log.error(automationLog, "Could not start osascript: \(error.localizedDescription)")
            return .failure(EkranError("The administrator prompt could not be shown: \(error.localizedDescription)"))
        }
        // The error output is small; reading it to the end also waits for the prompt and the command.
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .exit, process.terminationStatus == 0 { return .success(()) }

        let output = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if output.contains("(-128)") || output.range(of: "User cancel", options: .caseInsensitive) != nil {
            Log.info(automationLog, "Administrator authorization cancelled")
            return .failure(.cancelled)
        }
        let message = cleanedMessage(output)
        Log.error(automationLog, "Privileged command failed (status \(process.terminationStatus)): \(output.isEmpty ? "no output" : output)")
        return .failure(EkranError(message.isEmpty
            ? "The operation failed (osascript exited with status \(process.terminationStatus))."
            : "The operation failed: \(message)"))
    }

    /// "0:154: execution error: mkdir: /x: Permission denied (1)" → "mkdir: /x: Permission denied".
    private static func cleanedMessage(_ output: String) -> String {
        var text = output
        if let range = text.range(of: "execution error: ") { text = String(text[range.upperBound...]) }
        if let range = text.range(of: #" \(-?\d+\)$"#, options: .regularExpression) { text.removeSubrange(range) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

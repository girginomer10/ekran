import Foundation
import os

/// Logging: os.Logger (Console.app, subsystem "app.ekran") + an in-memory ring buffer shown in Settings › Advanced.
public enum Log {
    public enum Level: String, Sendable { case debug, info, warning, error }

    public struct Entry: Identifiable, Hashable, Sendable {
        public let id = UUID()
        public let date: Date
        public let level: Level
        public let category: String
        public let message: String
    }

    private static let lock = NSLock()
    private static var buffer: [Entry] = []
    private static let capacity = 600
    private static var loggers: [String: Logger] = [:]

    private static func logger(_ category: String) -> Logger {
        lock.lock()
        defer { lock.unlock() }
        if let l = loggers[category] { return l }
        let l = Logger(subsystem: "app.ekran", category: category)
        loggers[category] = l
        return l
    }

    public static func debug(_ category: String, _ message: @autoclosure () -> String) {
        guard debugEnabled else { return }
        write(.debug, category, message())
    }

    public static func info(_ category: String, _ message: @autoclosure () -> String) { write(.info, category, message()) }
    public static func warning(_ category: String, _ message: @autoclosure () -> String) { write(.warning, category, message()) }
    public static func error(_ category: String, _ message: @autoclosure () -> String) { write(.error, category, message()) }

    /// Mirrors GeneralSettings.debugLogging (set by SettingsStore).
    public static var debugEnabled = false

    private static func write(_ level: Level, _ category: String, _ message: String) {
        let l = logger(category)
        switch level {
        case .debug: l.debug("\(message, privacy: .public)")
        case .info: l.info("\(message, privacy: .public)")
        case .warning: l.warning("\(message, privacy: .public)")
        case .error: l.error("\(message, privacy: .public)")
        }
        let entry = Entry(date: Date(), level: level, category: category, message: message)
        lock.lock()
        buffer.append(entry)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        lock.unlock()
    }

    /// Snapshot of recent entries (oldest first).
    public static func recentEntries() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    public static func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
    }
}

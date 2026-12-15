import AppKit
import SwiftUI
import UniformTypeIdentifiers
import EkranCore

// MARK: - Logging

/// Log category used by the settings window.
enum SettingsLog {
    static let category = "EkranSettingsUI"

    static func info(_ message: @autoclosure () -> String) { Log.info(category, message()) }
    static func debug(_ message: @autoclosure () -> String) { Log.debug(category, message()) }
    static func error(_ message: @autoclosure () -> String) { Log.error(category, message()) }
}

// MARK: - Running service calls

enum UIAction {
    /// Runs a throwing service call; failures are logged and shown to the user (toast / OSD).
    static func run(_ context: String, _ block: () throws -> Void) {
        do {
            try block()
        } catch {
            AppState.shared.report(error, context: context)
        }
    }

    /// Like `run`, but returns the block's result (nil on failure).
    @discardableResult
    static func value<T>(_ context: String, _ block: () throws -> T) -> T? {
        do {
            return try block()
        } catch {
            AppState.shared.report(error, context: context)
            return nil
        }
    }

    /// Reports a user-facing error message without an underlying Error value.
    static func fail(_ context: String, _ message: String) {
        AppState.shared.report(EkranError(message), context: context)
    }
}

// MARK: - Bindings into SettingsStore

extension SettingsStore {
    /// Binding to a settings field. Writes go through `update`, so they are published and persisted automatically.
    func binding<Value: Equatable>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { newValue in
                guard self.settings[keyPath: keyPath] != newValue else { return }
                self.update { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    /// Binding to a per-display preference (the DisplaySettings entry is created on the first write).
    func displayBinding<Value: Equatable>(_ key: DisplayKey, _ keyPath: WritableKeyPath<DisplaySettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.displaySettings(for: key)[keyPath: keyPath] },
            set: { newValue in
                guard self.displaySettings(for: key)[keyPath: keyPath] != newValue else { return }
                self.updateDisplay(key) { $0[keyPath: keyPath] = newValue }
            }
        )
    }
}

extension Binding where Value == Bool {
    /// The logical negation of a Bool binding.
    var inverted: Binding<Bool> {
        Binding(get: { !self.wrappedValue }, set: { self.wrappedValue = !$0 })
    }
}

// MARK: - Pasteboard / Finder / panels

enum Pasteboard {
    static func copy(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

enum FinderHelper {
    /// Selects the file in Finder, or opens its folder when the file does not exist yet.
    static func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

enum FilePanels {
    /// Window to attach panels to (the settings window is key while the user clicks its buttons).
    private static var parentWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow
    }

    /// Shows a save panel and calls `completion` with the chosen URL.
    static func save(title: String, suggestedName: String, types: [UTType], completion: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = types
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        present(panel) { completion($0) }
    }

    /// Shows an open panel for a single file and calls `completion` with the chosen URL.
    static func open(title: String, types: [UTType], completion: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        present(panel) { completion($0) }
    }

    private static func present(_ panel: NSSavePanel, completion: @escaping (URL) -> Void) {
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
        if let window = parentWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    /// File-name friendly timestamp, e.g. "2026-12-13 1706".
    static var timestamp: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter.string(from: Date())
    }
}

// MARK: - Formatting

enum Format {
    /// Integer without grouping separators (resolutions must read "2560", not "2.560").
    static let plainInteger = IntegerFormatStyle<Int>.number.grouping(.never)
    /// Decimal with up to one fraction digit and no grouping.
    static let oneDecimal = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...1))

    static func percent(_ value: Double) -> String { value.percentString }

    static func seconds(_ value: Double) -> String {
        value < 1 ? String(format: "%.2f s", value) : String(format: "%.1f s", value)
    }

    static func multiplier(_ value: Double) -> String { String(format: "%.2f×", value) }

    static func decimal(_ value: Double, digits: Int = 2) -> String { String(format: "%.\(digits)f", value) }

    static func kelvin(_ value: Double) -> String { "\(Int(value.rounded())) K" }

    static func hex(_ value: UInt16, width: Int = 2) -> String { String(format: "0x%0\(width)X", value) }

    static func hex(_ value: UInt8) -> String { String(format: "0x%02X", value) }

    /// Parses "17", "0x11" or "11h" into a UInt16.
    static func parseUInt16(_ text: String) -> UInt16? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("0x") { return UInt16(trimmed.dropFirst(2), radix: 16) }
        if trimmed.hasSuffix("h") { return UInt16(trimmed.dropLast(), radix: 16) }
        return UInt16(trimmed)
    }

    static func resolution(_ width: Int, _ height: Int) -> String { "\(width) × \(height)" }
}

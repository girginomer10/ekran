import Foundation

/// Location of Ekran's data: ~/Library/Application Support/Ekran
public enum AppPaths {
    public static let supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Ekran", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    public static func file(_ name: String) -> URL { supportDirectory.appendingPathComponent(name) }
}

/// Tolerant JSON persistence for a Codable value. Missing keys in the stored file are filled from the
/// default value (deep merge of JSON objects), so adding fields never wipes user data.
public final class JSONStore<Value: Codable> {
    public let url: URL
    private let defaultValue: () -> Value
    private let queue = DispatchQueue(label: "app.ekran.jsonstore", qos: .utility)

    public init(fileName: String, defaultValue: @escaping @autoclosure () -> Value) {
        self.url = AppPaths.file(fileName)
        self.defaultValue = defaultValue
    }

    public func load() -> Value {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return defaultValue() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let direct = try? decoder.decode(Value.self, from: data) { return direct }
        // Merge stored JSON over the defaults to tolerate missing keys.
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let defaultsData = try encoder.encode(defaultValue())
            let defaultsObject = try JSONSerialization.jsonObject(with: defaultsData)
            let storedObject = try JSONSerialization.jsonObject(with: data)
            let merged = JSONStore.deepMerge(defaultsObject, storedObject)
            let mergedData = try JSONSerialization.data(withJSONObject: merged)
            return try decoder.decode(Value.self, from: mergedData)
        } catch {
            Log.error("store", "Could not decode \(url.lastPathComponent): \(error). Backing it up and using defaults.")
            let backup = url.deletingPathExtension().appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: url, to: backup)
            return defaultValue()
        }
    }

    /// Writes atomically on a background queue.
    public func save(_ value: Value) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else {
            Log.error("store", "Could not encode \(url.lastPathComponent)")
            return
        }
        let url = self.url
        queue.async {
            do { try data.write(to: url, options: .atomic) } catch {
                Log.error("store", "Could not write \(url.lastPathComponent): \(error)")
            }
        }
    }

    /// Synchronous save (used at quit). Logs failures without throwing.
    public func saveNow(_ value: Value) {
        do {
            try saveNowThrowing(value)
        } catch {
            Log.error("store", "Could not save \(url.lastPathComponent): \(error)")
        }
    }

    /// Synchronous atomic save that throws on encoding or filesystem errors.
    public func saveNowThrowing(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        let url = self.url
        try queue.sync {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }

    /// Synchronously removes the backing file (ignoring missing-file errors). Succeeds even on a full disk.
    public func removeNowThrowing() throws {
        let url = self.url
        try queue.sync {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                return
            }
        }
    }

    static func deepMerge(_ base: Any, _ override: Any) -> Any {
        guard let baseDict = base as? [String: Any], let overrideDict = override as? [String: Any] else { return override }
        var result = baseDict
        for (key, value) in overrideDict {
            if let existing = result[key] { result[key] = deepMerge(existing, value) } else { result[key] = value }
        }
        return result
    }
}

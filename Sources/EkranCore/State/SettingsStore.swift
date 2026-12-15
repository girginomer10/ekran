import Foundation
import Combine

/// Owns AppSettings. Mutate on the MAIN thread; changes are persisted (debounced) automatically.
///
/// Observing: `$settings` is a `@Published` publisher and therefore emits in **willSet** — inside such a sink use the
/// emitted value; re-reading `SettingsStore.shared.settings` there still returns the OLD value. `didChange` emits
/// after the new value is stored (prefer it for services that call back into other code that reads the store).
public final class SettingsStore: ObservableObject {
    public static let shared = SettingsStore()

    @Published public var settings: AppSettings {
        didSet {
            Log.debugEnabled = settings.general.debugLogging
            saveDebouncer.call { [weak self] in self?.saveNow() }
            didChange.send(settings)
        }
    }

    /// Emits the new settings after every change (didSet), on the thread that made the change (main).
    public let didChange = PassthroughSubject<AppSettings, Never>()

    private let store = JSONStore<AppSettings>(fileName: "settings.json", defaultValue: AppSettings())
    private let saveDebouncer = Debouncer(delay: 0.6)

    private init() {
        settings = store.load()
        Log.debugEnabled = settings.general.debugLogging
    }

    public var fileURL: URL { store.url }

    /// Mutates settings in one transaction (single publish/save).
    public func update(_ mutate: (inout AppSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        if copy != settings { settings = copy }
    }

    public func displaySettings(for key: DisplayKey) -> DisplaySettings {
        settings.displays[key] ?? DisplaySettings()
    }

    public func updateDisplay(_ key: DisplayKey, _ mutate: (inout DisplaySettings) -> Void) {
        update { s in
            var d = s.displays[key] ?? DisplaySettings()
            mutate(&d)
            s.displays[key] = d
        }
    }

    /// Persists immediately (also called at quit).
    public func saveNow() {
        saveDebouncer.cancel()
        store.saveNow(settings)
    }

    /// Replaces everything with defaults (keeps nothing).
    public func resetToDefaults() {
        settings = AppSettings()
    }

    /// Exports settings JSON (for backup / sharing).
    public func exportData() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(settings)
    }

    /// Imports settings JSON. Returns false if the data is invalid.
    @discardableResult
    public func importData(_ data: Data) -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let value = try? decoder.decode(AppSettings.self, from: data) else { return false }
        settings = value
        return true
    }
}

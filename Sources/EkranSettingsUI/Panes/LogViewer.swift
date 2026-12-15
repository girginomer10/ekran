import SwiftUI
import AppKit
import UniformTypeIdentifiers
import EkranCore

/// Minimum level shown by the log viewer.
enum LogLevelFilter: String, CaseIterable, Identifiable {
    case all, info, warning, error

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All levels"
        case .info: return "Info and above"
        case .warning: return "Warnings and errors"
        case .error: return "Errors only"
        }
    }

    func includes(_ level: Log.Level) -> Bool {
        Self.rank(level) >= minimumRank
    }

    private var minimumRank: Int {
        switch self {
        case .all: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    private static func rank(_ level: Log.Level) -> Int {
        switch level {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }
}

/// In-app view of Log.recentEntries(); refreshes every 2 seconds while the settings window is visible.
struct LogViewerSection: View {
    @ObservedObject private var store = SettingsStore.shared
    @State private var entries: [Log.Entry] = []
    @AppStorage("EkranSettings.logLevelFilter") private var filter: LogLevelFilter = .all
    @State private var search = ""
    @State private var follow = true
    @State private var windowBox = HostWindowBox()

    private static let refreshInterval: Duration = .seconds(2)

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static let exportFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    var body: some View {
        Section {
            toolbar
            logList
                .background(HostWindowReader(box: windowBox))
                .task {
                    while !Task.isCancelled {
                        if windowBox.isVisible { reload() }
                        try? await Task.sleep(for: Self.refreshInterval)
                    }
                }
            Toggle("Record debug messages", isOn: store.binding(\.general.debugLogging))
        } header: {
            HStack {
                Text("Log")
                Spacer()
                Text(countLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            SectionFooter("Shows the most recent messages of this session (up to 600). Debug messages are only recorded while “Record debug messages” is on. The complete log is in Console.app — filter by the subsystem app.ekran.")
        }
    }

    // MARK: Views

    private var toolbar: some View {
        HStack(spacing: 8) {
            Picker("Level", selection: $filter) {
                ForEach(LogLevelFilter.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
            .labelsHidden()
            .fixedSize()
            TextField("Search", text: $search, prompt: Text("Filter messages"))
                .textFieldStyle(.roundedBorder)
            Toggle("Follow", isOn: $follow)
                .toggleStyle(.checkbox)
                .help("Keep the newest message in view")
            CopyButton("Copy") { exportText(filtered) }
                .disabled(filtered.isEmpty)
            Button("Save…", action: save)
                .disabled(filtered.isEmpty)
            Button("Clear") {
                Log.clear()
                entries = []
                SettingsLog.info("Log cleared")
                reload()
            }
            .disabled(entries.isEmpty)
        }
        .controlSize(.small)
    }

    private var logList: some View {
        let visible = filtered
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(visible) { entry in
                        LogEntryRow(entry: entry, time: Self.timeFormatter.string(from: entry.date))
                            .id(entry.id)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay {
                if visible.isEmpty {
                    Text(entries.isEmpty ? "No log messages yet." : "No messages match the filter.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: visible.last?.id) { _, lastID in
                guard follow, let lastID else { return }
                proxy.scrollTo(lastID, anchor: .bottom)
            }
            .onChange(of: follow) { _, isOn in
                guard isOn, let lastID = visible.last?.id else { return }
                proxy.scrollTo(lastID, anchor: .bottom)
            }
            .onAppear {
                if follow, let lastID = visible.last?.id { proxy.scrollTo(lastID, anchor: .bottom) }
            }
        }
        .frame(height: 260)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor)))
    }

    // MARK: Data

    private var filtered: [Log.Entry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard filter.includes(entry.level) else { return false }
            guard !query.isEmpty else { return true }
            return entry.message.localizedCaseInsensitiveContains(query) || entry.category.localizedCaseInsensitiveContains(query)
        }
    }

    private var countLabel: String {
        let total = entries.count
        let shown = filtered.count
        let noun = total == 1 ? "message" : "messages"
        return shown == total ? "\(total) \(noun)" : "\(shown) of \(total) \(noun)"
    }

    private func reload() {
        let latest = Log.recentEntries()
        guard latest.count != entries.count || latest.last?.id != entries.last?.id || latest.first?.id != entries.first?.id else { return }
        entries = latest
    }

    private func exportText(_ list: [Log.Entry]) -> String {
        list.map { entry in
            "\(Self.exportFormatter.string(from: entry.date)) \(entry.level.rawValue.uppercased()) [\(entry.category)] \(entry.message)"
        }
        .joined(separator: "\n")
    }

    private func save() {
        let text = exportText(filtered)
        FilePanels.save(title: "Save Log", suggestedName: "Ekran Log \(FilePanels.timestamp).txt", types: [.plainText]) { url in
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
                SettingsLog.info("Saved log to \(url.path)")
            } catch {
                AppState.shared.report(error, context: "Save log")
            }
        }
    }
}

/// One log line: time, level, category and message.
private struct LogEntryRow: View {
    let entry: Log.Entry
    let time: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(time)
                .foregroundStyle(.secondary)
            Text(entry.level.rawValue.uppercased())
                .fontWeight(.semibold)
                .foregroundStyle(levelColor)
                .frame(width: 56, alignment: .leading)
            Text(entry.category)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 120, alignment: .leading)
            Text(entry.message)
                .foregroundStyle(entry.level == .error ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11, design: .monospaced))
        .textSelection(.enabled)
    }

    private var levelColor: Color {
        switch entry.level {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }
}

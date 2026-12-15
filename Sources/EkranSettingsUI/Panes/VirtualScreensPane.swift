import SwiftUI
import EkranCore

/// Virtual Screens: list with connect switches, templates, editor, delete.
struct VirtualScreensPane: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var editing: VirtualScreenDraft?
    @State private var pendingDelete: VirtualScreenConfig?

    private var supported: Bool { Services.virtualScreens?.isSupported ?? false }

    private var screens: [VirtualScreenConfig] {
        store.settings.virtualScreens.filter { !$0.isHiDPIMirrorHelper }
    }

    var body: some View {
        Form {
            if !supported {
                Section {
                    StatusLine(text: "Virtual screens are not supported on this Mac. They need the CGVirtualDisplay API of macOS 14 or later.",
                               systemImage: "exclamationmark.triangle.fill", color: .orange)
                }
            }
            screensSection
            usesSection
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { draft in
            VirtualScreenEditor(draft: draft)
        }
        .alert(deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { config in
            Button("Delete", role: .destructive) { delete(config) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The virtual screen is disconnected and its configuration is removed. Windows on it move to another display.")
        }
    }

    // MARK: List

    private var screensSection: some View {
        Section {
            if screens.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text("No virtual screens yet")
                    Text("Use “Add Virtual Screen” to create one from a template or with custom settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                ForEach(screens) { config in
                    VirtualScreenRow(config: config,
                                     displayID: state.connectedVirtualScreens[config.id],
                                     enabled: supported,
                                     onEdit: { editing = VirtualScreenDraft(config: config, isNew: false) },
                                     onDuplicate: { duplicate(config) },
                                     onDelete: { pendingDelete = config })
                }
            }
        } header: {
            HStack {
                Text("Virtual Screens")
                Spacer()
                addMenu
            }
        } footer: {
            SectionFooter("Virtual screens are extra displays that exist only in software. macOS treats them like real monitors: drag windows onto them, share or record them, or show them in a Picture in Picture window.")
        }
    }

    private var addMenu: some View {
        Menu {
            Section("Templates") {
                ForEach(Array(VirtualScreenConfig.templates.enumerated()), id: \.offset) { _, template in
                    Button(template.name) { add(from: template) }
                }
            }
            Divider()
            Button("Custom…") {
                var config = VirtualScreenConfig(name: uniqueName("Virtual Screen"))
                config.serialNumber = Self.newSerial()
                editing = VirtualScreenDraft(config: config, isNew: true)
            }
        } label: {
            Label("Add Virtual Screen", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!supported)
    }

    private var usesSection: some View {
        Section {
            Label("Use a virtual screen as a HiDPI canvas and show it in a Picture in Picture window or stream it to another display.", systemImage: "pip")
            Label("Share or record a separate desktop without exposing your real screens.", systemImage: "record.circle")
            Label("Keep windows arranged for a display that is not connected right now.", systemImage: "rectangle.3.group")
        } header: {
            Text("Ideas")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    // MARK: Actions

    private func add(from template: VirtualScreenConfig) {
        guard let service = Services.virtualScreens else {
            UIAction.fail("Add virtual screen", "Virtual screens are not available.")
            return
        }
        var config = template
        config.id = UUID()
        config.serialNumber = Self.newSerial()
        config.name = uniqueName(template.name)
        config.connectOnLaunch = false
        config.isHiDPIMirrorHelper = false
        config.helperForDisplay = nil
        let added = service.add(config)
        SettingsLog.info("Added virtual screen \(added.name) from template")
        AppState.shared.notify("Added “\(added.name)”. Turn it on to connect it.")
    }

    private func duplicate(_ source: VirtualScreenConfig) {
        guard let service = Services.virtualScreens else { return }
        var config = source
        config.id = UUID()
        config.serialNumber = Self.newSerial()
        config.name = uniqueName(source.name)
        config.connectOnLaunch = false
        let added = service.add(config)
        SettingsLog.info("Duplicated virtual screen \(source.name) as \(added.name)")
    }

    private func delete(_ config: VirtualScreenConfig) {
        pendingDelete = nil
        Services.virtualScreens?.remove(config.id)
        SettingsLog.info("Deleted virtual screen \(config.name)")
    }

    private var deleteTitle: String {
        guard let pendingDelete else { return "Delete virtual screen?" }
        return "Delete “\(pendingDelete.name)”?"
    }

    private func uniqueName(_ base: String) -> String {
        let existing = Set(store.settings.virtualScreens.map(\.name))
        guard existing.contains(base) else { return base }
        var index = 2
        while existing.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    static func newSerial() -> UInt32 {
        UInt32.random(in: 0x1000...0xFFFF_FFF0)
    }
}

/// One virtual screen in the list.
private struct VirtualScreenRow: View {
    let config: VirtualScreenConfig
    let displayID: DisplayID?
    let enabled: Bool
    let onEdit: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var state = AppState.shared

    private var connected: Bool { displayID != nil }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: connected ? "display" : "rectangle.dashed")
                .font(.system(size: 22))
                .foregroundStyle(connected ? Color.accentColor : Color.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(config.name).fontWeight(.medium)
                    if config.hiDPI { StatusBadge("HiDPI", color: .purple) }
                    if config.connectOnLaunch { StatusBadge("Auto-connect", color: .blue) }
                }
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(connected ? Color.green : Color.secondary)
            }
            Spacer()
            Toggle("Connected", isOn: connectBinding)
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!enabled)
                .help(connected ? "Disconnect this virtual screen" : "Connect this virtual screen")
            Menu {
                Button("Edit…", action: onEdit)
                Button("Duplicate", action: onDuplicate)
                Divider()
                Button("Delete…", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onEdit)
    }

    private var details: String {
        var parts = [config.aspectLabel, "up to \(config.maxWidth) × \(config.maxHeight) pt"]
        if let width = config.defaultWidth, let height = config.defaultHeight {
            parts.append("starts at \(width) × \(height)")
        }
        parts.append(String(format: "%g Hz", config.refreshRate))
        parts.append(String(format: "%g″", config.diagonalInches))
        return parts.joined(separator: " · ")
    }

    private var status: String {
        guard let displayID else { return "Disconnected" }
        var text = "Connected as display \(displayID)"
        if let info = state.display(displayID), let mode = info.currentMode {
            text += " — \(mode.resolutionLabel)\(mode.isHiDPI ? " HiDPI" : "")"
        }
        return text
    }

    private var connectBinding: Binding<Bool> {
        Binding(
            get: { connected },
            set: { connect in
                if connect {
                    UIAction.run("Connect “\(config.name)”") {
                        guard let service = Services.virtualScreens else { throw EkranError("Virtual screens are not available.") }
                        try service.connect(config.id)
                    }
                    SettingsLog.info("Connect virtual screen \(config.name)")
                } else {
                    Services.virtualScreens?.disconnect(config.id)
                    SettingsLog.info("Disconnect virtual screen \(config.name)")
                }
            }
        )
    }
}

/// A virtual screen being edited in the sheet.
struct VirtualScreenDraft: Identifiable {
    var config: VirtualScreenConfig
    let isNew: Bool
    var id: UUID { config.id }
}

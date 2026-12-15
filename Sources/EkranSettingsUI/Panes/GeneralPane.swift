import AppKit
import SwiftUI
import UniformTypeIdentifiers
import EkranCore

/// General: startup, menu bar, resolution list options, safety, backup.
struct GeneralPane: View {
    @ObservedObject private var store = SettingsStore.shared
    @State private var launchAtLogin = false
    @State private var confirmReset = false
    @State private var pendingImport: PendingImport?

    var body: some View {
        Form {
            startupSection
            menuBarSection
            resolutionSection
            safetySection
            linksSection
            backupSection
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshLaunchAtLogin)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLaunchAtLogin()
        }
        .confirmationDialog("Reset all settings to their defaults?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset Settings", role: .destructive, action: resetSettings)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all display preferences, virtual screens, presets, rules and keyboard shortcuts. It cannot be undone — consider exporting your settings first.")
        }
        .alert(importTitle, isPresented: importAlertPresented, presenting: pendingImport) { item in
            Button("Replace Settings", role: .destructive) { performImport(item) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("All current settings — display preferences, virtual screens, presets, rules and shortcuts — will be replaced by the imported file.")
        }
    }

    // MARK: Sections

    private var startupSection: some View {
        Section {
            Toggle("Launch Ekran at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                .disabled(Services.automation == nil)
        } header: {
            Text("Startup")
        } footer: {
            SectionFooter("Ekran starts silently in the menu bar. If macOS asks for approval, allow Ekran in System Settings › General › Login Items.")
        }
    }

    private var menuBarSection: some View {
        Section {
            Picker("Menu bar icon", selection: $store.settings.general.menuBarIcon) {
                ForEach(MenuBarIconStyle.allCases) { style in
                    Image(systemName: style.symbolName)
                        .help(style.title)
                        .tag(style)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)

            Toggle("Brightness sliders", isOn: $store.settings.general.menuShowsBrightness)
            Toggle("Show an All-displays brightness slider", isOn: $store.settings.general.menuShowsCombinedSlider)
                .help("One extra slider at the top of the menu that moves the brightness of every display together")
            Toggle("Resolutions", isOn: $store.settings.general.menuShowsResolutions)
            Toggle("Virtual screens", isOn: $store.settings.general.menuShowsVirtualScreens)
            Toggle("Presets", isOn: $store.settings.general.menuShowsPresets)
            Toggle("Quick toggles (HiDPI, HDR, PIP, blackout…)", isOn: $store.settings.general.menuShowsQuickToggles)
            Toggle("Sidecar devices", isOn: $store.settings.general.menuShowsSidecar)
        } header: {
            Text("Menu Bar")
        } footer: {
            SectionFooter("Choose the menu bar icon and which sections appear in the Ekran menu. The All-displays slider moves the brightness of every display together. Individual displays can be hidden from the menu in Displays › Overview.")
        }
    }

    private var resolutionSection: some View {
        Section {
            Toggle("Show hidden modes", isOn: $store.settings.general.showHiddenModes)
            Toggle("Show low-resolution duplicates of HiDPI modes", isOn: $store.settings.general.showLowResolutionModes)
            Toggle("Hide unsafe modes", isOn: $store.settings.general.hideUnsafeModes)
        } header: {
            Text("Resolution Lists")
        } footer: {
            SectionFooter("Hidden modes are supported by the display but not offered by macOS; they are applied through private APIs. Low-resolution duplicates are the blurry 1× variants of sizes that are also available in HiDPI. Unsafe modes are TV, interlaced and modes macOS marks as unusable for the desktop. These options apply to the menu and to Displays › Resolution.")
        }
    }

    private var safetySection: some View {
        Section {
            Toggle("Restore system colors when quitting", isOn: $store.settings.general.restoreColorsOnQuit)
            Toggle("Reconnect disconnected displays when quitting", isOn: $store.settings.general.reconnectDisplaysOnQuit)
            Toggle("Debug logging", isOn: $store.settings.general.debugLogging)
        } header: {
            Text("Safety & Diagnostics")
        } footer: {
            SectionFooter("Restoring colors removes software dimming and color adjustments from the screens when Ekran quits. Reconnecting makes sure no display stays soft-disconnected without Ekran running. Debug logging records detailed events in Advanced › Log and Console.app (subsystem app.ekran).")
        }
    }

    private var linksSection: some View {
        Section {
            Toggle("Allow links to change displays without asking", isOn: $store.settings.general.allowURLCommandsWithoutConfirmation)
        } header: {
            Text("Links")
        } footer: {
            SectionFooter("ekran:// links let Shortcuts, Stream Deck, Raycast and other launchers control Ekran. Any web page or app can open such a link, so Ekran normally asks before a link changes brightness, resolutions, connections, presets or other settings; links that only show information or open Ekran's windows always run directly. Turn this on only if you trust everything that can open links on this Mac — a malicious page could otherwise disconnect or black out your displays.")
        }
    }

    private var backupSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    exportSettings()
                } label: {
                    Label("Export Settings…", systemImage: "square.and.arrow.up")
                }
                Button {
                    chooseImportFile()
                } label: {
                    Label("Import Settings…", systemImage: "square.and.arrow.down")
                }
                Spacer()
                Button(role: .destructive) {
                    confirmReset = true
                } label: {
                    Label("Reset to Defaults…", systemImage: "arrow.counterclockwise")
                }
            }
        } header: {
            Text("Backup")
        } footer: {
            SectionFooter("Settings are saved automatically to \(store.fileURL.path). Export them to move your configuration to another Mac or to keep a backup.")
        }
    }

    // MARK: Launch at login

    private func refreshLaunchAtLogin() {
        launchAtLogin = Services.automation?.launchAtLoginEnabled ?? store.settings.general.launchAtLogin
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard let automation = Services.automation else { return }
        UIAction.run(enabled ? "Enable launch at login" : "Disable launch at login") {
            try automation.setLaunchAtLogin(enabled)
        }
        let actual = automation.launchAtLoginEnabled
        launchAtLogin = actual
        if store.settings.general.launchAtLogin != actual {
            store.update { $0.general.launchAtLogin = actual }
        }
        SettingsLog.info("Launch at login is now \(actual ? "on" : "off")")
    }

    // MARK: Export / import / reset

    private func exportSettings() {
        guard let data = store.exportData() else {
            UIAction.fail("Export settings", "The settings could not be encoded.")
            return
        }
        FilePanels.save(title: "Export Ekran Settings", suggestedName: "Ekran Settings \(FilePanels.timestamp).json", types: [.json]) { url in
            UIAction.run("Export settings") {
                try data.write(to: url, options: .atomic)
                SettingsLog.info("Exported settings to \(url.path)")
                AppState.shared.notify("Settings exported to \(url.lastPathComponent)")
            }
        }
    }

    private func chooseImportFile() {
        FilePanels.open(title: "Import Ekran Settings", types: [.json]) { url in
            UIAction.run("Import settings") {
                let data = try Data(contentsOf: url)
                pendingImport = PendingImport(url: url, data: data)
            }
        }
    }

    private var importTitle: String {
        guard let pendingImport else { return "Import settings?" }
        return "Import settings from “\(pendingImport.url.lastPathComponent)”?"
    }

    private var importAlertPresented: Binding<Bool> {
        Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } })
    }

    private func performImport(_ item: PendingImport) {
        pendingImport = nil
        if store.importData(item.data) {
            SettingsLog.info("Imported settings from \(item.url.path)")
            AppState.shared.notify("Settings imported from \(item.url.lastPathComponent)")
        } else {
            UIAction.fail("Import settings", "“\(item.url.lastPathComponent)” is not a valid Ekran settings file.")
        }
    }

    private func resetSettings() {
        store.resetToDefaults()
        SettingsLog.info("Settings were reset to defaults")
        AppState.shared.notify("All settings were reset to their defaults")
    }
}

private struct PendingImport: Identifiable {
    let id = UUID()
    let url: URL
    let data: Data
}

extension MenuBarIconStyle {
    var title: String {
        switch self {
        case .display: return "Display"
        case .sun: return "Sun"
        case .rectangles: return "Rectangles"
        case .displayHalf: return "Two displays"
        }
    }
}

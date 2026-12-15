import Foundation
import AppKit
import Combine
import ServiceManagement
import EkranCore

/// Launch at login through SMAppService.mainApp, kept in sync with settings.general.launchAtLogin both ways:
/// changing the setting registers/unregisters the app; the real status (which the user can change in
/// System Settings › General › Login Items) is reflected back into the setting at start and on activation.
final class LoginItemController {
    private var cancellables = Set<AnyCancellable>()

    /// Launch at login is on: the app is registered, possibly still waiting for the user's approval in
    /// System Settings › General › Login Items. The setting and the public API use this same definition,
    /// so a UI that writes `launchAtLoginEnabled` back into the setting never unregisters a pending item.
    var isEnabled: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    /// Registered and approved (the app really starts at the next login).
    var isApproved: Bool { SMAppService.mainApp.status == .enabled }

    func start() {
        syncSettingFromSystem()
        SettingsStore.shared.$settings
            .map(\.general.launchAtLogin)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] wanted in self?.settingChanged(wanted) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncSettingFromSystem() }
            .store(in: &cancellables)
    }

    func stop() {
        cancellables.removeAll()
    }

    /// Reflects the real login item status into the settings.
    func syncSettingFromSystem() {
        let actual = isEnabled
        guard SettingsStore.shared.settings.general.launchAtLogin != actual else { return }
        Log.debug(automationLog, "Launch at login is \(actual ? "on" : "off") in the system; updating the setting")
        SettingsStore.shared.update { $0.general.launchAtLogin = actual }
    }

    private func settingChanged(_ wanted: Bool) {
        guard wanted != isEnabled else { return }
        do {
            try set(wanted)
        } catch {
            AppState.shared.report(error, context: "Launch at login")
            syncSettingFromSystem()
        }
    }

    func set(_ enabled: Bool) throws {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw EkranError("Launch at login only works when Ekran runs from its application bundle. Move Ekran.app to the Applications folder, open it from there and try again.")
        }
        let service = SMAppService.mainApp
        do {
            if enabled {
                switch service.status {
                case .enabled:
                    break
                case .requiresApproval:
                    requestApproval()
                default:
                    try service.register()
                    if service.status == .requiresApproval { requestApproval() }
                }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        } catch {
            syncSettingFromSystem()
            throw EkranError("Could not \(enabled ? "enable" : "disable") launch at login: \(error.localizedDescription)")
        }
        if enabled && !isApproved {
            Log.info(automationLog, "Launch at login registered; waiting for approval in System Settings › General › Login Items")
        } else {
            Log.info(automationLog, "Launch at login \(enabled ? "enabled" : "disabled")")
        }
        syncSettingFromSystem()
    }

    private func requestApproval() {
        AppState.shared.notify("Allow Ekran in System Settings › General › Login Items to finish turning on launch at login.")
        SMAppService.openSystemSettingsLoginItems()
    }
}

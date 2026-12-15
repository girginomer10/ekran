import SwiftUI
import EkranCore

/// Keyboard: media keys, accessibility, OSD and global shortcuts.
struct KeyboardPane: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared

    private var keyboard: KeyboardSettings { store.settings.keyboard }
    private var osd: OSDSettings { store.settings.osd }

    var body: some View {
        Form {
            permissionSection
            mediaKeysSection
            osdSection
            HotkeysSection()
        }
        .formStyle(.grouped)
    }

    // MARK: Permission

    private var accessibilityGranted: Bool {
        state.permissions.accessibility || (Services.keyboard?.isAccessibilityTrusted ?? false)
    }

    private var permissionSection: some View {
        Section {
            PermissionRow(title: "Accessibility",
                          granted: accessibilityGranted,
                          explanation: "Needed to intercept the brightness and volume keys.",
                          requestTitle: "Request Access…") {
                Services.keyboard?.requestAccessibility()
                SettingsLog.info("Requested Accessibility permission")
            }
        } header: {
            Text("Permission")
        } footer: {
            SectionFooter("Enable Ekran in System Settings › Privacy & Security › Accessibility. Global shortcuts below work without this permission.")
        }
    }

    // MARK: Media keys

    private var mediaKeysSection: some View {
        Section {
            Toggle("Control brightness and volume with the media keys", isOn: $store.settings.keyboard.mediaKeysEnabled)
            Group {
                Picker("Brightness keys adjust", selection: $store.settings.keyboard.brightnessKeysTarget) {
                    ForEach(KeyTarget.allCases) { target in
                        Text(target.label).tag(target)
                    }
                }
                Toggle("Let macOS handle built-in and Apple displays", isOn: $store.settings.keyboard.passThroughForNativeDisplays)
                Toggle("Volume keys control display speakers (DDC)", isOn: $store.settings.keyboard.volumeKeysControlDisplays)
                Toggle("Treat F14 / F15 as brightness down / up", isOn: $store.settings.keyboard.useF14F15ForBrightness)
                Stepper(value: $store.settings.keyboard.stepCount, in: 4...100) {
                    LabeledContent("Steps for the full range", value: String(keyboard.stepCount))
                }
                Stepper(value: $store.settings.keyboard.fineStepCount, in: 16...400, step: 4) {
                    LabeledContent("Fine steps (with ⌥⇧)", value: String(keyboard.fineStepCount))
                }
            }
            .disabled(!keyboard.mediaKeysEnabled)
        } header: {
            Text("Media Keys")
        } footer: {
            SectionFooter("Brightness keys change hardware (DDC), native or software brightness of the chosen display and continue into the XDR range when that is allowed. With pass-through, macOS keeps handling displays it controls itself. Hold ⌥⇧ for fine steps, like on macOS (16 and 64 steps by default).")
        }
    }

    // MARK: OSD

    private var osdSection: some View {
        Section {
            Picker("Style", selection: $store.settings.osd.style) {
                ForEach(OSDStyle.allCases) { style in
                    Text(style.label).tag(style)
                }
            }
            Group {
                Picker("Position", selection: $store.settings.osd.position) {
                    ForEach(OSDPosition.allCases) { position in
                        Text(position.label).tag(position)
                    }
                }
                SliderRow(title: "Size", value: osd.scale, range: 0.5...2.0, step: 0.05, format: Format.multiplier,
                          onCommit: { value in store.update { $0.osd.scale = value } })
            }
            .disabled(osd.style != .custom)
            SliderRow(title: "Visible for", value: osd.duration, range: 0.5...5.0, step: 0.1, format: Format.seconds,
                      onCommit: { value in store.update { $0.osd.duration = value } })
                .disabled(osd.style == .none)
            HStack {
                Spacer()
                Button("Test OSD") {
                    Services.osd?.show(.brightness, value: 0.6, on: state.mainDisplayID)
                }
                .disabled(osd.style == .none || Services.osd == nil)
            }
        } header: {
            Text("On-Screen Display")
        } footer: {
            SectionFooter("Shown on the affected display when brightness, contrast or volume changes. The macOS native style uses the system's own indicator; position and size apply to the Ekran HUD.")
        }
    }
}

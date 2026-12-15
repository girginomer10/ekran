import SwiftUI
import EkranCore

/// Displays › Brightness & Color: brightness backend, live brightness, DDC range, XDR, color adjustments, ICC profile.
struct DisplayColorTab: View {
    let info: DisplayInfo
    let refreshTick: Int

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var profiles: [ColorProfileInfo] = []
    @State private var activeProfile: ColorProfileInfo?
    @State private var supportsGamma = true

    private var control: DisplayControlState { state.control(info.id) }
    private var displaySettings: DisplaySettings { store.displaySettings(for: info.key) }

    var body: some View {
        Form {
            brightnessSection
            hardwareSection
            colorSection
            profileSection
        }
        .formStyle(.grouped)
        .task(id: "\(info.id)-\(refreshTick)") {
            reload()
        }
    }

    private func reload() {
        supportsGamma = Services.color?.supportsGamma(info.id) ?? true
        profiles = Services.color?.availableProfiles() ?? []
        activeProfile = Services.color?.currentProfile(for: info.id)
    }

    // MARK: Brightness

    private var brightnessSection: some View {
        Section {
            Picker("Brightness control", selection: backendBinding) {
                ForEach(BrightnessBackendPreference.allCases) { preference in
                    Text(preference.label).tag(preference)
                }
            }
            LabeledContent("Active method") {
                // isPending: the backend of an external display is still being discovered (DDC).
                Text(control.backend == .none && control.isPending ? "Detecting…" : control.backend.label)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Brightness") {
                LiveSlider(value: control.unifiedLevel, range: 0...maxLevel, format: levelLabel,
                           onChange: { level in Services.brightness?.setLevel(level, for: info.id, animated: false) })
                    .frame(width: 268)
                    // A display still being discovered takes a level too; it is applied once the backend is known.
                    .disabled(!control.canControlBrightness || displaySettings.brightnessBackend == .disabled)
            }
            Toggle(isOn: store.displayBinding(info.key, \.xdrAllowed)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow XDR / HDR brightness boost")
                    Text(xdrCapability)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = control.lastError, !error.isEmpty {
                StatusLine(text: error, systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.callout)
            }
        } header: {
            Text("Brightness")
        } footer: {
            SectionFooter("Automatic picks native control for Apple and built-in displays, DDC/CI hardware control for external monitors that support it, and software dimming otherwise. With XDR allowed, the slider continues past 100 % into the display's extra HDR headroom.")
        }
    }

    private var maxLevel: Double {
        control.supportsXDR && store.settings.brightness.xdrInUnifiedRange && displaySettings.xdrAllowed ? 2 : 1
    }

    private func levelLabel(_ level: Double) -> String {
        guard level > 1.0001 else { return level.percentString }
        let boost = 1 + (level - 1) * (control.maxXDRBoost - 1)
        return String(format: "XDR %.1f×", boost)
    }

    private var xdrCapability: String {
        if control.supportsXDR {
            return String(format: "Up to %.1f× brightness (EDR headroom %.1f×)", control.maxXDRBoost, info.edrHeadroom)
        }
        if info.edrHeadroom > 1.01 {
            return String(format: "EDR headroom %.1f× — enable HDR or XDR upscaling to use it", info.edrHeadroom)
        }
        return "This display reports no extra HDR headroom"
    }

    private var backendBinding: Binding<BrightnessBackendPreference> {
        Binding(
            get: { displaySettings.brightnessBackend },
            set: { preference in
                guard preference != displaySettings.brightnessBackend else { return }
                store.updateDisplay(info.key) { $0.brightnessBackend = preference }
                Services.brightness?.refresh(info.id)
                SettingsLog.info("Brightness backend for \(state.displayName(info)): \(preference.label)")
            }
        )
    }

    // MARK: Hardware (DDC)

    private var hardwareSection: some View {
        Section {
            Toggle("Use DDC/CI hardware control", isOn: Binding(
                get: { displaySettings.ddcEnabled },
                set: { enabled in
                    store.updateDisplay(info.key) { $0.ddcEnabled = enabled }
                    Services.brightness?.refresh(info.id)
                }
            ))
            LabeledContent("Raw DDC range") {
                HStack(spacing: 6) {
                    TextField("Minimum", value: rawBinding(\.ddcMinValue), format: Format.plainInteger, prompt: Text("Auto"))
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                    Text("to")
                        .foregroundStyle(.secondary)
                    TextField("Maximum", value: rawBinding(\.ddcMaxValue), format: Format.plainInteger, prompt: Text("Auto"))
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                }
                .labelsHidden()
            }
            .disabled(!displaySettings.ddcEnabled)
            if let min = displaySettings.ddcMinValue, let max = displaySettings.ddcMaxValue, min >= max {
                StatusLine(text: "The minimum must be lower than the maximum.", systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.callout)
            }
        } header: {
            Text("Hardware Control")
        } footer: {
            SectionFooter(hardwareFooter)
        }
    }

    private var hardwareFooter: String {
        var text = "Maps 0–100 % to this raw DDC range. Narrow it if the monitor flickers, turns off or ignores values near the extremes; leave the fields empty to use the full range."
        if let max = control.ddcMaxBrightness {
            text += " The monitor reports a maximum of \(max)."
        }
        if !control.supportsDDC {
            text += " No DDC channel is currently available for this display."
        }
        return text
    }

    private func rawBinding(_ keyPath: WritableKeyPath<DisplaySettings, Int?>) -> Binding<Int?> {
        Binding(
            get: { displaySettings[keyPath: keyPath] },
            set: { value in
                let clamped = value.map { $0.clamped(to: 0...65_535) }
                guard displaySettings[keyPath: keyPath] != clamped else { return }
                store.updateDisplay(info.key) { $0[keyPath: keyPath] = clamped }
                Services.brightness?.refresh(info.id)
            }
        )
    }

    // MARK: Color adjustments

    private var colorSection: some View {
        Section {
            if !supportsGamma {
                StatusLine(text: "This display does not support gamma tables, so color adjustments cannot be applied.",
                           systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.callout)
            }
            Group {
                colorSlider("Contrast", \.contrast, range: 0.5...1.5, format: { Format.decimal($0) })
                colorSlider("Gamma", \.gamma, range: 0.3...3.0, format: { Format.decimal($0) })
                colorSlider("Red", \.redGain, range: 0...1, format: Format.percent)
                colorSlider("Green", \.greenGain, range: 0...1, format: Format.percent)
                colorSlider("Blue", \.blueGain, range: 0...1, format: Format.percent)
                colorSlider("Temperature", \.temperature, range: 1900...10000, step: 50, format: Format.kelvin)
                colorSlider("Black level", \.blackLevel, range: 0...0.3, format: Format.percent)
                Toggle("Invert colors", isOn: Binding(
                    get: { displaySettings.colorAdjustment.invert },
                    set: { invert in
                        var adjustment = displaySettings.colorAdjustment
                        adjustment.invert = invert
                        commitAdjustment(adjustment)
                    }
                ))
            }
            .disabled(!supportsGamma)
            HStack {
                temperatureSwatch
                Spacer()
                Button("Reset Color Adjustments") {
                    commitAdjustment(.identity)
                }
                .disabled(displaySettings.colorAdjustment.isIdentity)
            }
        } header: {
            Text("Color Adjustments")
        } footer: {
            SectionFooter("Applied live through the display's gamma table, on top of the color profile. Contrast and gamma shape the tone curve, gains scale each channel, temperature shifts the white point (6500 K is neutral) and black level lifts the darkest tones.")
        }
    }

    private func colorSlider(_ title: String, _ keyPath: WritableKeyPath<ColorAdjustment, Double>, range: ClosedRange<Double>,
                             step: Double? = nil, format: @escaping (Double) -> String) -> some View {
        SliderRow(title: title, value: displaySettings.colorAdjustment[keyPath: keyPath], range: range, step: step, format: format,
                  onChange: { value in
                      Services.color?.setAdjustment(adjustment(setting: keyPath, to: value), for: info.id)
                  },
                  onCommit: { value in
                      commitAdjustment(adjustment(setting: keyPath, to: value))
                  })
    }

    private func adjustment(setting keyPath: WritableKeyPath<ColorAdjustment, Double>, to value: Double) -> ColorAdjustment {
        var adjustment = displaySettings.colorAdjustment
        adjustment[keyPath: keyPath] = value
        return adjustment
    }

    private func commitAdjustment(_ adjustment: ColorAdjustment) {
        if displaySettings.colorAdjustment != adjustment {
            store.updateDisplay(info.key) { $0.colorAdjustment = adjustment }
        }
        Services.color?.setAdjustment(adjustment, for: info.id)
        SettingsLog.debug("Color adjustment for \(state.displayName(info)): \(adjustment)")
    }

    private var temperatureSwatch: some View {
        let kelvin = displaySettings.colorAdjustment.temperature
        let rgb = ColorAdjustment.rgbMultipliers(forKelvin: kelvin)
        return HStack(spacing: 6) {
            Circle()
                .fill(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2)))
                .frame(width: 14, height: 14)
            Text("White point \(Format.kelvin(kelvin))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Color profile

    private var profileSection: some View {
        Section {
            Picker("Color profile", selection: profileBinding) {
                Text("Factory default").tag(String?.none)
                if let missing = missingProfilePath {
                    Text("Missing: \((missing as NSString).lastPathComponent)").tag(Optional(missing))
                }
                if !userProfiles.isEmpty {
                    Section("Installed") {
                        ForEach(userProfiles) { profile in
                            Text(profile.name).tag(Optional(profile.path))
                        }
                    }
                }
                if !systemProfiles.isEmpty {
                    Section("System") {
                        ForEach(systemProfiles) { profile in
                            Text(profile.name).tag(Optional(profile.path))
                        }
                    }
                }
            }
            if let activeProfile {
                LabeledContent("In use") {
                    HStack(spacing: 6) {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(activeProfile.name)
                            if let space = activeProfile.colorSpace {
                                Text(space)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            FinderHelper.reveal(URL(fileURLWithPath: activeProfile.path))
                        } label: {
                            Image(systemName: "magnifyingglass.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Show the profile in Finder")
                    }
                }
            }
        } header: {
            Text("Color Profile")
        } footer: {
            SectionFooter("ICC profiles installed in the system, /Library and ~/Library ColorSync folders. “Factory default” restores the profile macOS assigns to this display.")
        }
    }

    private var userProfiles: [ColorProfileInfo] {
        profiles.filter { !$0.isSystem }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var systemProfiles: [ColorProfileInfo] {
        profiles.filter(\.isSystem).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// A persisted profile path that is no longer installed (kept selectable so the picker stays consistent).
    private var missingProfilePath: String? {
        guard let path = displaySettings.colorProfilePath, !profiles.contains(where: { $0.path == path }) else { return nil }
        return path
    }

    private var profileBinding: Binding<String?> {
        Binding(
            get: { displaySettings.colorProfilePath },
            set: { path in
                guard path != displaySettings.colorProfilePath else { return }
                let profile = path.flatMap { selected in profiles.first { $0.path == selected } }
                if path != nil && profile == nil { return }
                let succeeded = UIAction.value("Set color profile") { () -> Bool in
                    guard let service = Services.color else { throw EkranError("The color service is not available.") }
                    try service.setProfile(profile, for: info.id)
                    return true
                } ?? false
                guard succeeded else { return }
                if displaySettings.colorProfilePath != profile?.path {
                    store.updateDisplay(info.key) { $0.colorProfilePath = profile?.path }
                }
                activeProfile = Services.color?.currentProfile(for: info.id)
                SettingsLog.info("Color profile for \(state.displayName(info)): \(profile?.name ?? "factory default")")
            }
        )
    }
}

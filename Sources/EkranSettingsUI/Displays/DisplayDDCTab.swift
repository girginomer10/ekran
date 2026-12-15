import SwiftUI
import EkranCore

/// Displays › DDC: DDC/CI status, input source, power, hardware controls, raw VCP access, capabilities.
struct DisplayDDCTab: View {
    let info: DisplayInfo
    let refreshTick: Int

    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared

    @State private var available = false
    /// True until the DDC service finished its first channel scan after launch (availability is unknown until then).
    @State private var scanning = false
    @State private var probe: DDCProbeResult?
    @State private var probing = false
    @State private var rowStates: [UInt8: VCPRowState] = [:]
    @State private var writeTexts: [UInt8: String] = [:]
    @State private var readingAll = false
    @State private var capabilities: String?
    @State private var parsedCapabilities: DDCCapabilities?
    @State private var capabilitiesError: String?
    @State private var loadingCapabilities = false
    @State private var pendingWrite: PendingVCPWrite?
    @State private var pendingInput: UInt16?
    @State private var pendingPower: DDCPowerMode?
    @State private var newCustomInput = ""
    /// Custom VCP row: the code (hex) and the value to write.
    @State private var customCodeText = ""
    @State private var customValueText = ""

    /// "Momentary" codes that trigger an action when written (restore factory settings…).
    private static let actionCodes: Set<UInt8> = [0x04, 0x05, 0x08]

    private var control: DisplayControlState { state.control(info.id) }
    private var displaySettings: DisplaySettings { store.displaySettings(for: info.key) }

    var body: some View {
        Group {
            if let reason = unsupportedReason {
                ContentUnavailableView {
                    Label("DDC/CI Not Available", systemImage: "cable.connector.slash")
                } description: {
                    Text(reason)
                }
            } else {
                Form {
                    statusSection
                    inputSection
                    powerSection
                    controlsSection
                    vcpSection
                    extraCodesSection
                    capabilitiesSection
                }
                .formStyle(.grouped)
            }
        }
        .task(id: AvailabilityKey(display: info.id, tick: refreshTick, supportsDDC: control.supportsDDC)) {
            await updateAvailability()
        }
        .alert(writeTitle, isPresented: Binding(get: { pendingWrite != nil }, set: { if !$0 { pendingWrite = nil } }),
               presenting: pendingWrite) { write in
            Button("Write", role: .destructive) { perform(write) }
            Button("Cancel", role: .cancel) {}
        } message: { write in
            Text(writeWarning(for: write.code))
        }
        .alert("Switch input source?", isPresented: Binding(get: { pendingInput != nil }, set: { if !$0 { pendingInput = nil } }),
               presenting: pendingInput) { raw in
            Button("Switch to \(inputLabel(raw))") { switchInput(raw) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The display will show the other input. If nothing is connected there, it goes blank — use the monitor's own buttons (or another Mac/PC on that input) to switch back.")
        }
        .alert(powerTitle, isPresented: Binding(get: { pendingPower != nil }, set: { if !$0 { pendingPower = nil } }),
               presenting: pendingPower) { mode in
            Button(mode.name, role: .destructive) { setPower(mode) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The monitor is switched through DDC/CI. Many monitors cannot be woken over DDC once they are off — you may need to press the monitor's power button or reconnect the cable.")
        }
    }

    private var unsupportedReason: String? {
        switch info.kind {
        case .builtIn: return "Built-in displays are controlled natively; DDC/CI is only used for external monitors."
        case .virtual: return "Virtual screens have no hardware to talk to."
        case .sidecar: return "Sidecar displays (iPad) do not support DDC/CI."
        case .airPlay: return "AirPlay displays do not support DDC/CI."
        case .external, .unknown: return nil
        }
    }

    // MARK: Availability

    private struct AvailabilityKey: Hashable {
        let display: DisplayID
        let tick: Int
        let supportsDDC: Bool
    }

    /// Reads the channel availability, waiting for the DDC service's first scan after launch (until it has finished,
    /// every display reports "not available").
    private func updateAvailability() async {
        guard let ddc = Services.ddc else {
            scanning = false
            available = false
            return
        }
        while !ddc.hasCompletedInitialScan {
            scanning = true
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
        }
        scanning = false
        available = ddc.isAvailable(for: info.id)
    }

    // MARK: Status

    private var statusSection: some View {
        Section {
            LabeledContent("DDC/CI channel") {
                if scanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Scanning…").foregroundStyle(.secondary)
                    }
                } else {
                    StatusLine(text: available ? "Available" : "Not found",
                               systemImage: available ? "checkmark.circle.fill" : "xmark.circle.fill",
                               color: available ? .green : .red)
                }
            }
            if let hint = control.lastError, !hint.isEmpty {
                StatusLine(text: hint, systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.callout)
            }
            if !displaySettings.ddcEnabled {
                StatusLine(text: "DDC brightness control is turned off for this display in Brightness & Color.",
                           systemImage: "info.circle", color: .secondary)
                    .font(.callout)
            }
            if let probe {
                LabeledContent("Detected controls") {
                    Text(probeSummary(probe))
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Rescan Displays") { rescan() }
                Button("Probe Controls") { runProbe() }
                    .disabled(!available || probing)
                if probing { ProgressView().controlSize(.small) }
            }
        } header: {
            Text("Status")
        } footer: {
            SectionFooter("DDC/CI lets Ekran change the monitor's real backlight, contrast, volume and input. Some docks, adapters, TVs and the HDMI port of certain Macs do not pass DDC through — software dimming is used then.")
        }
    }

    private func rescan() {
        Services.ddc?.rescan()
        SettingsLog.info("DDC rescan requested")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            available = Services.ddc?.isAvailable(for: info.id) ?? false
        }
    }

    private func runProbe() {
        guard let ddc = Services.ddc else { return }
        probing = true
        ddc.probe(info.id) { result in
            probe = result
            probing = false
            SettingsLog.debug("DDC probe for \(info.name): \(result)")
        }
    }

    private func probeSummary(_ probe: DDCProbeResult) -> String {
        var parts: [String] = []
        if let value = probe.brightness { parts.append("Brightness \(value.current)/\(value.max)") }
        if let value = probe.contrast { parts.append("Contrast \(value.current)/\(value.max)") }
        if let value = probe.volume { parts.append("Volume \(value.current)/\(value.max)") }
        if probe.mute != nil { parts.append("Mute") }
        if let value = probe.inputSource { parts.append("Input \(DDCInputSource.name(for: value.current))") }
        if probe.powerMode != nil { parts.append("Power") }
        if parts.isEmpty { return probe.assumedWritable ? "No readable controls (write-only monitor)" : "No controls answered" }
        return parts.joined(separator: " · ")
    }

    // MARK: Input source

    private var inputSection: some View {
        Section {
            Picker("Input source", selection: Binding<UInt16?>(
                get: { control.inputSource },
                set: { raw in
                    if let raw, raw != control.inputSource { pendingInput = raw }
                }
            )) {
                if control.inputSource == nil {
                    Text("Unknown").tag(UInt16?.none)
                }
                ForEach(inputOptions, id: \.self) { raw in
                    Text(inputLabel(raw)).tag(Optional(raw))
                }
            }
            .disabled(!available)
            DisclosureGroup("Names & custom inputs") {
                ForEach(inputOptions, id: \.self) { raw in
                    HStack(spacing: 8) {
                        Text(Format.hex(raw))
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .leading)
                        TextField(DDCInputSource.name(for: raw), text: inputNameBinding(raw), prompt: Text(DDCInputSource.name(for: raw)))
                            .labelsHidden()
                        if displaySettings.customInputSources.contains(raw) {
                            Button {
                                removeCustomInput(raw)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove this custom input")
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("Raw value", text: $newCustomInput, prompt: Text("Raw value, e.g. 0x0F"))
                        .labelsHidden()
                        .frame(width: 170)
                        .onSubmit(addCustomInput)
                    Button("Add Input", action: addCustomInput)
                        .disabled(Format.parseUInt16(newCustomInput) == nil)
                    Spacer()
                }
            }
        } header: {
            Text("Input Source")
        } footer: {
            SectionFooter(inputFooter)
        }
    }

    private var inputFooter: String {
        var text = "Give inputs your own names (e.g. “Work PC”) — they are used in the menu and the command line. Add vendor-specific values your monitor uses that are not in the standard list."
        if parsedCapabilities?.codes[0x60]?.isEmpty == false {
            text += " The list shows the inputs reported in the monitor's capabilities."
        }
        return text
    }

    private var inputOptions: [UInt16] {
        var list: [UInt16]
        if let supported = parsedCapabilities?.codes[0x60], !supported.isEmpty {
            list = supported
        } else {
            list = DDCInputSource.allCases.map(\.rawValue)
        }
        for raw in displaySettings.customInputSources where !list.contains(raw) { list.append(raw) }
        if let current = control.inputSource, !list.contains(current) { list.append(current) }
        return list
    }

    private func customName(_ raw: UInt16) -> String? {
        displaySettings.inputSourceName(for: raw)
    }

    private func inputLabel(_ raw: UInt16) -> String {
        let base = customName(raw) ?? DDCInputSource.name(for: raw)
        return "\(base) (\(Format.hex(raw)))"
    }

    private func inputNameBinding(_ raw: UInt16) -> Binding<String> {
        Binding(
            get: { displaySettings.inputSourceNames[String(raw)] ?? "" },
            set: { text in
                store.updateDisplay(info.key) { settings in
                    if text.trimmingCharacters(in: .whitespaces).isEmpty {
                        settings.inputSourceNames.removeValue(forKey: String(raw))
                    } else {
                        settings.inputSourceNames[String(raw)] = text
                    }
                }
            }
        )
    }

    private func addCustomInput() {
        guard let raw = Format.parseUInt16(newCustomInput) else { return }
        store.updateDisplay(info.key) { settings in
            if !settings.customInputSources.contains(raw) { settings.customInputSources.append(raw) }
        }
        newCustomInput = ""
        SettingsLog.info("Added custom input \(Format.hex(raw)) for \(info.name)")
    }

    private func removeCustomInput(_ raw: UInt16) {
        store.updateDisplay(info.key) { settings in
            settings.customInputSources.removeAll { $0 == raw }
            settings.inputSourceNames.removeValue(forKey: String(raw))
        }
    }

    private func switchInput(_ raw: UInt16) {
        pendingInput = nil
        Services.brightness?.setInputSource(raw, for: info.id)
        SettingsLog.info("Input source \(Format.hex(raw)) on \(state.displayName(info))")
    }

    // MARK: Power

    private var powerSection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(DDCPowerMode.allCases, id: \.self) { mode in
                    Button(mode.name) {
                        if mode == .on { setPower(mode) } else { pendingPower = mode }
                    }
                }
            }
            .disabled(!available)
        } header: {
            Text("Power")
        } footer: {
            SectionFooter("Standby and Off put the monitor to sleep through DDC/CI. To blank a display without touching the hardware, use Blackout in the Ekran menu.")
        }
    }

    private var powerTitle: String {
        guard let pendingPower else { return "Change power mode?" }
        return "Switch “\(state.displayName(info))” to \(pendingPower.name)?"
    }

    private func setPower(_ mode: DDCPowerMode) {
        pendingPower = nil
        Services.brightness?.setPowerMode(mode, for: info.id)
        SettingsLog.info("Power mode \(mode.name) on \(state.displayName(info))")
    }

    // MARK: Hardware controls

    @ViewBuilder private var controlsSection: some View {
        if control.contrast != nil || control.volume != nil || control.isMuted != nil {
            Section {
                if let contrast = control.contrast {
                    LabeledContent("Contrast") {
                        LiveSlider(value: contrast, range: 0...1, format: Format.percent,
                                   onChange: { value in Services.brightness?.setContrast(value, for: info.id) })
                            .frame(width: 268)
                    }
                }
                if let volume = control.volume {
                    LabeledContent("Volume") {
                        LiveSlider(value: volume, range: 0...1, format: Format.percent,
                                   onChange: { value in Services.brightness?.setVolume(value, for: info.id) })
                            .frame(width: 268)
                    }
                }
                if let muted = control.isMuted {
                    Toggle("Mute", isOn: Binding(get: { muted }, set: { Services.brightness?.setMuted($0, for: info.id) }))
                }
            } header: {
                Text("Hardware Controls")
            } footer: {
                SectionFooter("Contrast and volume of the monitor itself (DDC/CI). Volume works for speakers built into the monitor or connected to its headphone jack.")
            }
        }
    }

    // MARK: VCP codes

    private var vcpSection: some View {
        Section {
            ForEach(VCPCode.known, id: \.rawValue) { code in
                vcpRow(code)
            }
            customCodeRow
        } header: {
            HStack {
                Text("VCP Codes")
                Spacer()
                Button(readingAll ? "Stop" : "Read All") {
                    if readingAll { readingAll = false } else { readAll() }
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(!available)
            }
        } footer: {
            SectionFooter("Raw access to MCCS controls. Values are decimal (or hex with 0x). Use “Custom code” for any other code, e.g. manufacturer controls in the 0xE0–0xFF range (codes are hex). Monitors differ in what they accept: writing can switch inputs, power the display off or restore factory settings.")
        }
    }

    /// Codes the monitor lists in its capabilities that are not in the built-in list.
    private var extraCodes: [VCPCode] {
        guard let parsed = parsedCapabilities else { return [] }
        let known = Set(VCPCode.known.map(\.rawValue))
        return parsed.supportedCodes.subtracting(known).sorted().map { VCPCode($0) }
    }

    @ViewBuilder private var extraCodesSection: some View {
        if !extraCodes.isEmpty {
            Section {
                ForEach(extraCodes, id: \.rawValue) { code in
                    vcpRow(code)
                }
            } header: {
                Text("Other Codes Reported by the Monitor")
            } footer: {
                SectionFooter("These codes come from the monitor's capabilities string but have no standard name in Ekran — many are manufacturer specific. Read them first and only write values you know.")
            }
        }
    }

    // MARK: Custom code

    /// The code typed into the custom row. VCP codes are hexadecimal: "F4", "0xF4" and "F4h" all mean 0xF4.
    private var customCode: VCPCode? {
        var text = customCodeText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("0x") {
            text.removeFirst(2)
        } else if text.hasSuffix("h") {
            text.removeLast()
        }
        guard (1...2).contains(text.count), let raw = UInt8(text, radix: 16) else { return nil }
        return VCPCode(raw)
    }

    private var customCodeRow: some View {
        let code = customCode
        let busy = code.map { rowStates[$0.rawValue] == .reading || rowStates[$0.rawValue] == .writing } ?? false
        let value = Format.parseUInt16(customValueText)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text("Custom code")
                    if let code {
                        Text("· \(code.name)")
                            .foregroundStyle(.secondary)
                        if Self.actionCodes.contains(code.rawValue) {
                            StatusBadge("Action", color: .red)
                        } else if parsedCapabilities?.supportedCodes.contains(code.rawValue) == true {
                            StatusBadge("Supported", color: .green)
                        }
                    }
                }
                if let code {
                    rowStatus(code.rawValue)
                } else if !customCodeText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("Enter a hex code from 00 to FF.").font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            TextField("Code", text: $customCodeText, prompt: Text("0xF4"))
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
                .frame(width: 58)
                .help("VCP code in hex, e.g. F4 or 0xF4")
            Button("Read") {
                if let code { read(code) }
            }
            .disabled(code == nil || busy || readingAll || !available)
            TextField("Value", text: $customValueText, prompt: Text("Value"))
                .labelsHidden()
                .frame(width: 64)
                .multilineTextAlignment(.trailing)
            Button("Write…") {
                if let code, let value { pendingWrite = PendingVCPWrite(code: code, value: value) }
            }
            .disabled(code == nil || value == nil || busy || !available)
        }
        .onChange(of: code) {
            // A value belongs to the code it was read for or typed against.
            customValueText = ""
        }
    }

    private func vcpRow(_ code: VCPCode) -> some View {
        let raw = code.rawValue
        let busy = rowStates[raw] == .reading || rowStates[raw] == .writing
        return HStack(spacing: 8) {
            Text(Format.hex(raw))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(code.name)
                    if Self.actionCodes.contains(raw) {
                        StatusBadge("Action", color: .red)
                    } else if parsedCapabilities?.supportedCodes.contains(raw) == true {
                        StatusBadge("Supported", color: .green)
                    }
                }
                rowStatus(raw)
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button("Read") { read(code) }
                .disabled(busy || readingAll || !available)
            TextField("Value", text: writeTextBinding(raw), prompt: Text("Value"))
                .labelsHidden()
                .frame(width: 64)
                .multilineTextAlignment(.trailing)
            Button("Write…") {
                if let value = Format.parseUInt16(writeTexts[raw] ?? "") {
                    pendingWrite = PendingVCPWrite(code: code, value: value)
                }
            }
            .disabled(busy || !available || Format.parseUInt16(writeTexts[raw] ?? "") == nil)
        }
    }

    @ViewBuilder private func rowStatus(_ raw: UInt8) -> some View {
        switch rowStates[raw] {
        case .reading:
            Text("Reading…").font(.caption).foregroundStyle(.secondary)
        case .writing:
            Text("Writing…").font(.caption).foregroundStyle(.secondary)
        case .value(let value):
            Text(valueDescription(value, raw: raw)).font(.caption).foregroundStyle(.secondary)
        case .written(let value):
            Text("Wrote \(String(value))").font(.caption).foregroundStyle(.green)
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red)
        case nil:
            if let allowed = parsedCapabilities?.codes[raw], !allowed.isEmpty {
                Text("Allowed: " + allowed.map { Format.hex($0) }.joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            } else {
                EmptyView()
            }
        }
    }

    private func valueDescription(_ value: VCPValue, raw: UInt8) -> String {
        var text = "Current \(value.current) · Max \(value.max)"
        if raw == VCPCode.inputSource.rawValue {
            text += " · \(customName(value.current) ?? DDCInputSource.name(for: value.current))"
        } else if raw == VCPCode.powerMode.rawValue, let mode = DDCPowerMode(rawValue: value.current) {
            text += " · \(mode.name)"
        }
        return text
    }

    private func writeTextBinding(_ raw: UInt8) -> Binding<String> {
        Binding(get: { writeTexts[raw] ?? "" }, set: { writeTexts[raw] = $0 })
    }

    private func read(_ code: VCPCode, completion: (() -> Void)? = nil) {
        guard let ddc = Services.ddc else {
            rowStates[code.rawValue] = .failed("The DDC service is not available.")
            completion?()
            return
        }
        rowStates[code.rawValue] = .reading
        ddc.read(code, for: info.id) { result in
            switch result {
            case .success(let value):
                rowStates[code.rawValue] = .value(value)
                if (writeTexts[code.rawValue] ?? "").isEmpty { writeTexts[code.rawValue] = String(value.current) }
                if customCode == code, customValueText.isEmpty { customValueText = String(value.current) }
            case .failure(let error):
                rowStates[code.rawValue] = .failed(error.errorDescription ?? "Read failed.")
            }
            completion?()
        }
    }

    /// Reads every listed code (built-in and capability-only) one after another, skipping action codes.
    private func readAll() {
        let codes = (VCPCode.known + extraCodes).filter { !Self.actionCodes.contains($0.rawValue) }
        readingAll = true
        readSequentially(codes[...])
    }

    private func readSequentially(_ codes: ArraySlice<VCPCode>) {
        guard readingAll, let code = codes.first else {
            readingAll = false
            return
        }
        read(code) { readSequentially(codes.dropFirst()) }
    }

    private var writeTitle: String {
        guard let pendingWrite else { return "Write VCP value?" }
        return "Write \(pendingWrite.value) to \(pendingWrite.code.name) (\(Format.hex(pendingWrite.code.rawValue)))?"
    }

    private func writeWarning(for code: VCPCode) -> String {
        switch code.rawValue {
        case 0x04, 0x05, 0x08:
            return "This resets settings on the monitor itself (factory defaults). It cannot be undone from Ekran."
        case 0x60:
            return "Writing the input source switches the monitor to another input; if nothing is connected there it goes blank."
        case 0xD6:
            return "Writing the power mode can turn the monitor off. Some monitors can only be woken with their power button."
        default:
            return "Raw DDC writes go straight to the monitor. Unsupported values may be ignored, misinterpreted, or change unrelated settings. Only continue if you know what this code does on your monitor."
        }
    }

    private func perform(_ write: PendingVCPWrite) {
        pendingWrite = nil
        guard let ddc = Services.ddc else {
            UIAction.fail("DDC write", "The DDC service is not available.")
            return
        }
        let raw = write.code.rawValue
        rowStates[raw] = .writing
        SettingsLog.info("DDC write \(Format.hex(raw)) = \(write.value) on \(state.displayName(info))")
        ddc.write(write.code, value: write.value, for: info.id) { result in
            switch result {
            case .success:
                rowStates[raw] = .written(write.value)
                if !Self.actionCodes.contains(raw) {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(400))
                        read(write.code)
                    }
                }
            case .failure(let error):
                rowStates[raw] = .failed(error.errorDescription ?? "Write failed.")
                AppState.shared.report(error, context: "DDC write \(write.code.name)")
            }
        }
    }

    // MARK: Capabilities

    private var capabilitiesSection: some View {
        Section {
            HStack {
                Button(loadingCapabilities ? "Reading…" : "Read Capabilities", action: readCapabilities)
                    .disabled(loadingCapabilities || !available)
                if loadingCapabilities { ProgressView().controlSize(.small) }
                Spacer()
                if let capabilities {
                    CopyButton("Copy") { capabilities }
                        .buttonStyle(.borderless)
                }
            }
            if let parsed = parsedCapabilities {
                if let model = parsed.model { LabeledContent("Model", value: model) }
                if let type = parsed.type { LabeledContent("Type", value: type) }
                if let version = parsed.mccsVersion { LabeledContent("MCCS version", value: version) }
                LabeledContent("Supported VCP codes", value: String(parsed.codes.count))
            }
            if let capabilities {
                MonospacedTextBox(text: capabilities, height: 110)
            }
            if let capabilitiesError {
                StatusLine(text: capabilitiesError, systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.callout)
            }
        } header: {
            Text("Capabilities")
        } footer: {
            SectionFooter("The capabilities string is the monitor's own list of supported controls and values. Reading it takes a few seconds on most monitors.")
        }
    }

    private func readCapabilities() {
        guard let ddc = Services.ddc else { return }
        loadingCapabilities = true
        capabilitiesError = nil
        ddc.capabilitiesString(for: info.id) { result in
            loadingCapabilities = false
            switch result {
            case .success(let string):
                capabilities = string
                parsedCapabilities = DDCCapabilities.parse(string)
                SettingsLog.debug("DDC capabilities for \(info.name): \(string)")
            case .failure(let error):
                capabilities = nil
                parsedCapabilities = nil
                capabilitiesError = error.errorDescription ?? "Could not read the capabilities."
            }
        }
    }
}

private enum VCPRowState: Equatable {
    case reading
    case writing
    case value(VCPValue)
    case written(UInt16)
    case failed(String)
}

private struct PendingVCPWrite: Identifiable {
    let id = UUID()
    let code: VCPCode
    let value: UInt16
}

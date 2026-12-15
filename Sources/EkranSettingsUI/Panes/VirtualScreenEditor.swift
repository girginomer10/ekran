import SwiftUI
import EkranCore

/// Sheet for creating or editing a virtual screen.
struct VirtualScreenEditor: View {
    let draft: VirtualScreenDraft

    @Environment(\.dismiss) private var dismiss
    @State private var config: VirtualScreenConfig
    @State private var matchAspect: Bool
    @State private var customWidth: Int?
    @State private var customHeight: Int?
    @State private var confirmDelete = false

    private static let aspectPresets: [(String, Int, Int)] = [
        ("16:9", 16, 9), ("16:10", 16, 10), ("21:9", 21, 9), ("32:9", 32, 9), ("3:2", 3, 2), ("4:3", 4, 3),
        ("5:4", 5, 4), ("1:1", 1, 1), ("9:16", 9, 16), ("10:16", 10, 16),
    ]
    private static let refreshRates: [Double] = [24, 25, 30, 48, 50, 60, 72, 75, 90, 100, 120, 144, 165, 240]
    private static let sizeRange = 320...8192

    init(draft: VirtualScreenDraft) {
        self.draft = draft
        let config = draft.config
        _config = State(initialValue: config)
        let matches = config.aspectWidth > 0 && config.aspectHeight > 0
            && abs(Double(config.maxWidth) * Double(config.aspectHeight) / Double(config.aspectWidth) - Double(config.maxHeight)) <= 2
        _matchAspect = State(initialValue: matches)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                generalSection
                sizeSection
                modesSection
                customSection
            }
            .formStyle(.grouped)
            Divider()
            footerBar
        }
        .frame(minWidth: 540, idealWidth: 580, maxWidth: 760, minHeight: 420, idealHeight: 560, maxHeight: 900)
        .onChange(of: config.aspectWidth) { syncHeight() }
        .onChange(of: config.aspectHeight) { syncHeight() }
        .onChange(of: config.maxWidth) { syncHeight() }
        .onChange(of: matchAspect) { syncHeight() }
        .alert("Delete “\(draft.config.name)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The virtual screen is disconnected and its configuration is removed.")
        }
    }

    // MARK: Sections

    private var generalSection: some View {
        Section {
            TextField("Name", text: $config.name)
            Toggle("Connect when Ekran launches", isOn: $config.connectOnLaunch)
        } header: {
            Text(draft.isNew ? "New Virtual Screen" : "Virtual Screen")
        }
    }

    private var sizeSection: some View {
        Section {
            LabeledContent("Aspect ratio") {
                HStack(spacing: 4) {
                    TextField("Width ratio", value: $config.aspectWidth, format: Format.plainInteger)
                        .frame(width: 46)
                        .multilineTextAlignment(.trailing)
                    Text(":")
                    TextField("Height ratio", value: $config.aspectHeight, format: Format.plainInteger)
                        .frame(width: 46)
                    Menu {
                        ForEach(Self.aspectPresets, id: \.0) { preset in
                            Button(preset.0) {
                                config.aspectWidth = preset.1
                                config.aspectHeight = preset.2
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Common aspect ratios")
                }
                .labelsHidden()
            }
            Toggle("Keep the maximum size in this aspect ratio", isOn: $matchAspect)
            LabeledContent("Maximum size") {
                HStack(spacing: 4) {
                    TextField("Maximum width", value: $config.maxWidth, format: Format.plainInteger)
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                    Text("×")
                    TextField("Maximum height", value: $config.maxHeight, format: Format.plainInteger)
                        .frame(width: 64)
                        .disabled(matchAspect)
                    Text("points")
                        .foregroundStyle(.secondary)
                }
                .labelsHidden()
            }
            Picker("Starts at", selection: defaultSizeBinding) {
                Text("Largest (\(Format.resolution(config.maxWidth, config.maxHeight)))").tag(ResolutionSize?.none)
                ForEach(defaultOptions) { size in
                    Text(size.label).tag(Optional(size))
                }
            }
            LabeledContent("Diagonal") {
                HStack(spacing: 4) {
                    TextField("Diagonal", value: $config.diagonalInches, format: Format.oneDecimal)
                        .frame(width: 54)
                        .multilineTextAlignment(.trailing)
                    Text("inches")
                        .foregroundStyle(.secondary)
                    Stepper("Diagonal", value: $config.diagonalInches, in: 5...300, step: 0.5)
                        .labelsHidden()
                }
                .labelsHidden()
            }
        } header: {
            Text("Size")
        } footer: {
            SectionFooter(sizeFooter)
        }
    }

    private var sizeFooter: String {
        var text = "Sizes are in points — the logical size of the desktop. With HiDPI, the screen renders twice as many pixels in each direction."
        if let ppi {
            text += String(format: " At this diagonal the screen reports about %.0f pixels per inch.", ppi)
        }
        return text
    }

    private var ppi: Double? {
        guard config.diagonalInches > 0, config.maxWidth > 0, config.maxHeight > 0 else { return nil }
        let factor = config.hiDPI ? 2.0 : 1.0
        let width = Double(config.maxWidth) * factor
        let height = Double(config.maxHeight) * factor
        return (width * width + height * height).squareRoot() / config.diagonalInches
    }

    private var modesSection: some View {
        Section {
            Toggle("HiDPI (Retina) modes", isOn: $config.hiDPI)
            Picker("Refresh rate", selection: $config.refreshRate) {
                ForEach(refreshOptions, id: \.self) { rate in
                    Text(String(format: "%g Hz", rate)).tag(rate)
                }
            }
            Toggle("Offer smaller resolutions in this aspect ratio", isOn: $config.generateModeLadder)
            if !offeredSizes.isEmpty {
                LabeledContent("Resolutions") {
                    Text(offeredSizes.map(\.label).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("Modes")
        } footer: {
            SectionFooter("These are exactly the sizes the screen offers once it is connected. HiDPI modes look like the listed sizes but render at double resolution for crisp text. Changing modes of a connected screen reconnects it.")
        }
    }

    private var customSection: some View {
        Section {
            ForEach(config.customResolutions) { size in
                HStack {
                    Text(size.label)
                    Spacer()
                    Button {
                        config.customResolutions.removeAll { $0 == size }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this resolution")
                }
            }
            HStack(spacing: 6) {
                TextField("Width", value: $customWidth, format: Format.plainInteger, prompt: Text("Width"))
                    .frame(width: 70)
                    .labelsHidden()
                Text("×")
                TextField("Height", value: $customHeight, format: Format.plainInteger, prompt: Text("Height"))
                    .frame(width: 70)
                    .labelsHidden()
                Button("Add Resolution", action: addCustomResolution)
                    .disabled(newCustomSize == nil)
                Spacer()
            }
        } header: {
            Text("Custom Resolutions")
        } footer: {
            SectionFooter("Extra sizes in points, in any aspect ratio. Each must be between \(Self.sizeRange.lowerBound) and \(Self.sizeRange.upperBound) points per side.")
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if !draft.isNew {
                Button("Delete…", role: .destructive) { confirmDelete = true }
            }
            Spacer()
            if let problem = validationProblem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(draft.isNew ? "Add" : "Save", action: save)
                .keyboardShortcut(.defaultAction)
                .disabled(validationProblem != nil)
        }
        .padding(16)
    }

    // MARK: Derived values

    private var refreshOptions: [Double] {
        var options = Self.refreshRates
        if !options.contains(config.refreshRate) && config.refreshRate > 0 {
            options.append(config.refreshRate)
            options.sort()
        }
        return options
    }

    /// The point resolutions the screen gets for the edited settings — computed by the virtual screen service with
    /// the same algorithm `connect` uses (maximum, starting size, custom sizes and the generated ladder), largest first.
    private var offeredSizes: [ResolutionSize] {
        guard sizeProblem == nil, let service = Services.virtualScreens else { return [] }
        return service.plannedResolutions(for: config).sorted { a, b in
            let areaA = a.width * a.height, areaB = b.width * b.height
            return areaA != areaB ? areaA > areaB : a.width > b.width
        }
    }

    private var maxSize: ResolutionSize { ResolutionSize(width: config.maxWidth, height: config.maxHeight) }

    /// "Starts at" choices besides "Largest": every planned resolution below the maximum.
    private var defaultOptions: [ResolutionSize] {
        offeredSizes.filter { $0 != maxSize }
    }

    private var currentDefault: ResolutionSize? {
        guard let width = config.defaultWidth, let height = config.defaultHeight else { return nil }
        return ResolutionSize(width: width, height: height)
    }

    /// A starting size the screen would actually use. The service ignores sizes it does not create (e.g. larger than
    /// the maximum) and starts at the maximum then, so those show as "Largest".
    private var effectiveDefault: ResolutionSize? {
        guard let current = currentDefault, current != maxSize, defaultOptions.contains(current) else { return nil }
        return current
    }

    private var defaultSizeBinding: Binding<ResolutionSize?> {
        Binding(
            get: { effectiveDefault },
            set: { size in
                config.defaultWidth = size?.width
                config.defaultHeight = size?.height
            }
        )
    }

    private var newCustomSize: ResolutionSize? {
        guard let width = customWidth, let height = customHeight,
              Self.sizeRange.contains(width), Self.sizeRange.contains(height) else { return nil }
        let size = ResolutionSize(width: width, height: height)
        return config.customResolutions.contains(size) ? nil : size
    }

    /// Problems with the aspect ratio or maximum size (the inputs of the resolution preview).
    private var sizeProblem: String? {
        if config.aspectWidth <= 0 || config.aspectHeight <= 0 { return "The aspect ratio must be positive." }
        if !Self.sizeRange.contains(config.maxWidth) || !Self.sizeRange.contains(config.maxHeight) {
            return "The maximum size must be between \(Self.sizeRange.lowerBound) and \(Self.sizeRange.upperBound) points."
        }
        return nil
    }

    private var validationProblem: String? {
        if config.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a name." }
        if let sizeProblem { return sizeProblem }
        if config.refreshRate <= 0 { return "Choose a refresh rate." }
        if config.diagonalInches < 5 || config.diagonalInches > 300 { return "The diagonal must be between 5 and 300 inches." }
        return nil
    }

    // MARK: Actions

    private func syncHeight() {
        guard matchAspect, config.aspectWidth > 0, config.aspectHeight > 0, config.maxWidth > 0 else { return }
        var height = Int((Double(config.maxWidth) * Double(config.aspectHeight) / Double(config.aspectWidth)).rounded())
        if height % 2 == 1 { height += 1 }
        if config.maxHeight != height { config.maxHeight = height }
    }

    private func addCustomResolution() {
        guard let size = newCustomSize else { return }
        config.customResolutions.append(size)
        config.customResolutions.sort { $0.width * $0.height > $1.width * $1.height }
        customWidth = nil
        customHeight = nil
    }

    private func save() {
        guard validationProblem == nil else { return }
        guard let service = Services.virtualScreens else {
            UIAction.fail(draft.isNew ? "Add virtual screen" : "Save virtual screen", "Virtual screens are not available.")
            return
        }
        var final = config
        final.name = final.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // A starting size the screen would not create (e.g. larger than a reduced maximum) is ignored by the service;
        // drop it so the configuration says what actually happens ("Largest").
        if let current = currentDefault, current != maxSize, effectiveDefault == nil, !offeredSizes.isEmpty {
            final.defaultWidth = nil
            final.defaultHeight = nil
        }
        if draft.isNew {
            let added = service.add(final)
            SettingsLog.info("Added virtual screen \(added.name)")
        } else {
            service.update(final)
            SettingsLog.info("Updated virtual screen \(final.name)")
        }
        dismiss()
    }

    private func delete() {
        Services.virtualScreens?.remove(draft.config.id)
        SettingsLog.info("Deleted virtual screen \(draft.config.name)")
        dismiss()
    }
}

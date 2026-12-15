import SwiftUI
import EkranCore

/// Picture in Picture & streaming: permission, start controls, running sessions, default options.
struct PIPPane: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = SettingsStore.shared
    @State private var source: PIPSourceChoice?
    @State private var target: DisplayID?

    var body: some View {
        Form {
            permissionSection
            startSection
            sessionsSection
            defaultsSection
        }
        .formStyle(.grouped)
    }

    // MARK: Permission

    private var hasPermission: Bool {
        state.permissions.screenRecording || (Services.stream?.hasScreenCapturePermission ?? false)
    }

    private var permissionSection: some View {
        Section {
            PermissionRow(title: "Screen Recording",
                          granted: hasPermission,
                          explanation: "Needed to capture a display or window for Picture in Picture and streaming.",
                          requestTitle: "Request Access…") {
                Services.stream?.requestScreenCapturePermission()
                SettingsLog.info("Requested Screen Recording permission")
            }
        } header: {
            Text("Permission")
        } footer: {
            SectionFooter("If access was denied before, enable Ekran in System Settings › Privacy & Security › Screen & System Audio Recording. macOS may ask you to relaunch Ekran afterwards.")
        }
    }

    // MARK: Start

    /// The chosen source; falls back to the main display when nothing (or a display that went away) is chosen.
    private var effectiveSource: PIPSourceChoice? {
        switch source {
        case .window:
            return .window
        case .display(let id) where state.visibleDisplays.contains(where: { $0.id == id }):
            return .display(id)
        default:
            return state.mainVisibleDisplay.map { .display($0.id) }
        }
    }

    private var sourceDisplay: DisplayID? {
        if case .display(let id) = effectiveSource { return id }
        return nil
    }

    private var targetCandidates: [DisplayInfo] {
        state.visibleDisplays.filter { $0.id != sourceDisplay }
    }

    private var selectedTarget: DisplayID? {
        guard sourceDisplay != nil, let target, targetCandidates.contains(where: { $0.id == target }) else { return nil }
        return target
    }

    private var startSection: some View {
        Section {
            Picker("Source", selection: Binding(get: { effectiveSource }, set: { source = $0 })) {
                ForEach(state.visibleDisplays) { display in
                    Text(state.displayName(display)).tag(Optional(PIPSourceChoice.display(display.id)))
                }
                Divider()
                Text("Window…").tag(Optional(PIPSourceChoice.window))
            }
            if sourceDisplay != nil {
                Picker("Show in", selection: Binding(get: { selectedTarget }, set: { target = $0 })) {
                    Text("Floating window").tag(DisplayID?.none)
                    ForEach(targetCandidates) { display in
                        Text("Full screen on \(state.displayName(display))").tag(Optional(display.id))
                    }
                }
            }
            HStack {
                if !hasPermission {
                    StatusLine(text: "Screen Recording access is required.", systemImage: "exclamationmark.triangle.fill", color: .orange)
                        .font(.callout)
                }
                Spacer()
                Button(startTitle, action: start)
                    .disabled(effectiveSource == nil || Services.stream == nil)
            }
        } header: {
            Text("Start")
        } footer: {
            SectionFooter("A floating window shows a live, resizable view of a display, or of a single window — choose “Window…” and pick it; the view follows the window across displays and Spaces. Full screen streaming covers another display with the source — useful for showing a virtual screen on a projector or TV, or mirroring with independent resolutions.")
        }
    }

    private var startTitle: String {
        switch effectiveSource {
        case .window: return "Choose Window…"
        case .display, nil: return selectedTarget == nil ? "Start Picture in Picture" : "Start Streaming"
        }
    }

    private func start() {
        guard let stream = Services.stream, let choice = effectiveSource else { return }
        let options = store.settings.pip
        switch choice {
        case .window:
            stream.pickWindowForPIP(options: options)
            SettingsLog.info("Window picker opened for Picture in Picture")
        case .display(let source):
            let sourceName = state.displayName(source)
            let sessionID: UUID?
            if let selectedTarget {
                sessionID = stream.startStream(source: source, target: selectedTarget, options: options)
                SettingsLog.info("Start stream \(sourceName) → \(state.displayName(selectedTarget))")
            } else {
                sessionID = stream.startPIP(source: source, options: options)
                SettingsLog.info("Start PIP of \(sourceName)")
            }
            if sessionID == nil {
                SettingsLog.error("Could not start capturing \(sourceName)")
            }
        }
    }

    // MARK: Sessions

    private var sessionsSection: some View {
        Section {
            if state.streamSessions.isEmpty {
                Text("No Picture in Picture windows or streams are running.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(state.streamSessions) { session in
                    StreamSessionRow(session: session)
                }
            }
        } header: {
            HStack {
                Text("Running")
                Spacer()
                if !state.streamSessions.isEmpty {
                    Button("Stop All") {
                        Services.stream?.stopAll()
                        SettingsLog.info("Stopped all PIP sessions")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        } footer: {
            SectionFooter("Expand a session to change its options live — including click-through, crop and opacity.")
        }
    }

    // MARK: Defaults

    private var defaultsSection: some View {
        Section {
            PIPOptionsFields(options: store.settings.pip, isPIP: true, showsInitialScale: true, live: false) { options in
                store.update { $0.pip = options }
            }
        } header: {
            Text("Default Options")
        } footer: {
            SectionFooter("Used for new windows and streams started here, from the menu, with hotkeys, by rules or from the command line. Click-through lets clicks pass through a floating window to the windows underneath; turn it off again from the Ekran menu or here in Settings › Picture in Picture › Running. The crop area is measured in percent of the source from its top-left corner.")
        }
    }
}

/// What the Start section captures: a display, or a window picked with the system window picker.
private enum PIPSourceChoice: Hashable {
    case display(DisplayID)
    case window
}

/// A running PIP window / stream with live option editing.
private struct StreamSessionRow: View {
    let session: StreamSessionInfo

    @ObservedObject private var state = AppState.shared
    @State private var expanded = false
    @State private var options: PIPOptions

    init(session: StreamSessionInfo) {
        self.session = session
        _options = State(initialValue: session.options)
    }

    var body: some View {
        row
            .onChange(of: session.options) { _, newOptions in
                if newOptions != options { options = newOptions }
            }
            .onChange(of: session.isLive) { _, isLive in
                // Failed sessions linger briefly so the user can read the error; collapse any open options.
                if !isLive { expanded = false }
            }
    }

    /// Live option editing only applies while the session is alive (starting, running or restarting); failed sessions
    /// linger briefly to show their error without interactive options, matching EkranMenuUI's StreamSessionRow.
    @ViewBuilder
    private var row: some View {
        if session.isLive {
            DisclosureGroup(isExpanded: $expanded) {
                PIPOptionsFields(options: options, isPIP: session.isPIP, showsInitialScale: false, live: true) { newOptions in
                    guard session.isLive else { return }
                    options = newOptions
                    Services.stream?.updateOptions(newOptions, for: session.id)
                }
            } label: {
                header
            }
        } else {
            header
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(session.isRunning ? Color.accentColor : Color.secondary)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(session.error == nil ? Color.secondary : Color.red)
            }
            Spacer()
            Button("Stop") {
                Services.stream?.stop(session.id)
                SettingsLog.info("Stopped session \(session.id)")
            }
        }
    }

    private var symbol: String {
        if session.isWindowSession { return "macwindow" }
        return session.isPIP ? "pip" : "rectangle.inset.filled.on.rectangle"
    }

    private var title: String {
        if session.isWindowSession {
            let window = session.sourceTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Window"
            return "\(window) — floating window"
        }
        // Sessions record the capture source; show a HiDPI helper as the panel it serves.
        let source = state.displayName(state.physicalDisplay(for: session.sourceDisplayID))
        guard let target = session.targetDisplayID else { return "\(source) — floating window" }
        return "\(source) → \(state.displayName(target))"
    }

    private var status: String {
        if let error = session.error, !error.isEmpty { return error }
        // Live but not running yet: the window is open and capture is still starting.
        var parts = [session.isRunning ? "Running" : (session.isLive ? "Starting…" : "Stopped")]
        if let fps = session.measuredFPS { parts.append(String(format: "%.0f fps", fps)) }
        parts.append("target \(session.options.frameRate) fps")
        if session.options.clickThrough { parts.append("click-through") }
        if !session.options.crop.isFull { parts.append("cropped") }
        return parts.joined(separator: " · ")
    }
}

/// Editable fields for PIPOptions. `live` sends slider changes continuously (running sessions);
/// otherwise sliders commit once on release (defaults).
struct PIPOptionsFields: View {
    let options: PIPOptions
    let isPIP: Bool
    let showsInitialScale: Bool
    let live: Bool
    let onChange: (PIPOptions) -> Void

    private static let frameRates = [10, 15, 24, 30, 60, 120]

    var body: some View {
        Picker("Frame rate", selection: binding(\.frameRate)) {
            ForEach(frameRateOptions, id: \.self) { rate in
                Text("\(String(rate)) fps").tag(rate)
            }
        }
        Toggle("Show the mouse pointer", isOn: binding(\.showsCursor))
        Toggle("Capture at native resolution", isOn: binding(\.captureAtNativeResolution))
        Toggle("Keep aspect ratio", isOn: binding(\.keepAspectRatio))
        if isPIP {
            Toggle("Always on top", isOn: binding(\.alwaysOnTop))
            Toggle("Click-through", isOn: binding(\.clickThrough))
            Toggle("Borderless window", isOn: binding(\.borderless))
            Toggle("Show on all Spaces", isOn: binding(\.showOnAllSpaces))
        }
        SliderRow(title: "Opacity", value: options.opacity, range: 0.2...1, step: 0.01, format: Format.percent,
                  onChange: live ? { value in update(\.opacity, value) } : nil,
                  onCommit: { value in update(\.opacity, value) })
        if isPIP && showsInitialScale {
            SliderRow(title: "Initial window size", value: options.initialScale, range: 0.1...1, step: 0.05, format: Format.percent,
                      onCommit: { value in update(\.initialScale, value) })
        }
        Picker("Rotation", selection: binding(\.rotation)) {
            Text("None").tag(0)
            Text("90°").tag(90)
            Text("180°").tag(180)
            Text("270°").tag(270)
        }
        Toggle("Flip horizontally", isOn: binding(\.flipHorizontal))
        Toggle("Flip vertically", isOn: binding(\.flipVertical))
        CropEditor(crop: options.crop) { crop in update(\.crop, crop) }
    }

    private var frameRateOptions: [Int] {
        var rates = Self.frameRates
        if !rates.contains(options.frameRate) && options.frameRate > 0 {
            rates.append(options.frameRate)
            rates.sort()
        }
        return rates
    }

    private func binding<T: Equatable>(_ keyPath: WritableKeyPath<PIPOptions, T>) -> Binding<T> {
        Binding(
            get: { options[keyPath: keyPath] },
            set: { value in update(keyPath, value) }
        )
    }

    private func update<T: Equatable>(_ keyPath: WritableKeyPath<PIPOptions, T>, _ value: T) {
        guard options[keyPath: keyPath] != value else { return }
        var copy = options
        copy[keyPath: keyPath] = value
        onChange(copy)
    }
}

// MARK: - Crop

/// Crop presets — the same rectangles the PIP window's Crop menu offers. Normalized to the source with the origin
/// at its top-left corner (the convention the stream service and ScreenCaptureKit's sourceRect use).
enum CropPreset: String, CaseIterable, Identifiable {
    case full, leftHalf, rightHalf, topHalf, bottomHalf, center

    var id: String { rawValue }

    var title: String {
        switch self {
        case .full: return "None (whole source)"
        case .leftHalf: return "Left half"
        case .rightHalf: return "Right half"
        case .topHalf: return "Top half"
        case .bottomHalf: return "Bottom half"
        case .center: return "Center 50%"
        }
    }

    var rect: NormalizedRect {
        switch self {
        case .full: return .full
        case .leftHalf: return NormalizedRect(x: 0, y: 0, width: 0.5, height: 1)
        case .rightHalf: return NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .topHalf: return NormalizedRect(x: 0, y: 0, width: 1, height: 0.5)
        case .bottomHalf: return NormalizedRect(x: 0, y: 0.5, width: 1, height: 0.5)
        case .center: return NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        }
    }

    /// The preset `rect` corresponds to, nil for a custom crop.
    static func matching(_ rect: NormalizedRect) -> CropPreset? {
        if rect.isFull { return .full }
        return allCases.first { $0.rect.matchesCrop(rect) }
    }
}

extension NormalizedRect {
    /// Smallest crop side (fraction of the source), as enforced by the stream service.
    static let minimumCropSide = 0.05

    /// Clamped into the unit square with the stream service's minimum size; near-full rectangles become `.full`.
    func clampedCrop() -> NormalizedRect {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else { return .full }
        let minimum = Self.minimumCropSide
        let nx = min(max(x, 0), 1 - minimum)
        let ny = min(max(y, 0), 1 - minimum)
        let nw = min(max(width, minimum), 1 - nx)
        let nh = min(max(height, minimum), 1 - ny)
        let rect = NormalizedRect(x: nx, y: ny, width: nw, height: nh)
        return rect.isFull ? .full : rect
    }

    func matchesCrop(_ other: NormalizedRect) -> Bool {
        abs(x - other.x) < 0.001 && abs(y - other.y) < 0.001
            && abs(width - other.width) < 0.001 && abs(height - other.height) < 0.001
    }
}

/// Crop preset picker plus an editable area (percent of the source, from its top-left corner).
private struct CropEditor: View {
    let crop: NormalizedRect
    let onChange: (NormalizedRect) -> Void

    var body: some View {
        Picker("Crop", selection: presetBinding) {
            ForEach(CropPreset.allCases) { preset in
                Text(preset.title).tag(Optional(preset))
            }
            if CropPreset.matching(crop) == nil {
                Text("Custom").tag(CropPreset?.none)
            }
        }
        LabeledContent("Crop area") {
            HStack(spacing: 10) {
                field("X", \.x, help: "Left edge, in percent of the source width")
                field("Y", \.y, help: "Top edge, in percent of the source height")
                field("W", \.width, help: "Width, in percent of the source width")
                field("H", \.height, help: "Height, in percent of the source height")
            }
        }
    }

    private var presetBinding: Binding<CropPreset?> {
        Binding(
            get: { CropPreset.matching(crop) },
            set: { preset in
                guard let preset else { return }
                commit(preset.rect)
            }
        )
    }

    private func field(_ label: String, _ keyPath: WritableKeyPath<NormalizedRect, Double>, help: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .foregroundStyle(.secondary)
            TextField(label, value: percentBinding(keyPath), format: Format.oneDecimal)
                .labelsHidden()
                .frame(width: 46)
                .multilineTextAlignment(.trailing)
            Text("%")
                .foregroundStyle(.secondary)
        }
        .help(help)
    }

    private func percentBinding(_ keyPath: WritableKeyPath<NormalizedRect, Double>) -> Binding<Double> {
        Binding(
            get: { (crop[keyPath: keyPath] * 1000).rounded() / 10 },
            set: { percent in
                var rect = crop
                rect[keyPath: keyPath] = percent / 100
                commit(rect)
            }
        )
    }

    private func commit(_ rect: NormalizedRect) {
        let clamped = rect.clampedCrop()
        guard !clamped.matchesCrop(crop) else { return }
        onChange(clamped)
    }
}

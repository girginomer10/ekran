import AppKit
import SwiftUI
import EkranCore

// MARK: - Text helpers

/// Secondary explanatory text used in section footers.
struct SectionFooter: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Small capsule badge ("Main", "HiDPI", "Hidden"…).
struct StatusBadge: View {
    let text: String
    var color: Color = .secondary
    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

/// Coloured status line with an icon (e.g. "DDC available").
struct StatusLine: View {
    let text: String
    let systemImage: String
    let color: Color
    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(color)
        }
    }
}

// MARK: - Sliders

/// Slider for a value owned elsewhere (settings, AppState or a service). While the user drags it shows a local
/// draft, calls `onChange` live (throttled to 30 Hz) and `onCommit` once when the user lets go; afterwards it
/// follows `value` again.
struct LiveSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var format: ((Double) -> String)?
    var labelWidth: CGFloat = 58
    var onChange: ((Double) -> Void)?
    var onCommit: ((Double) -> Void)?

    @State private var draft: Double?
    @State private var editing = false
    @State private var throttler = Throttler(interval: 1.0 / 30)
    @State private var settleTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 10) {
            slider
            if let format {
                Text(format(draft ?? value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: labelWidth, alignment: .trailing)
            }
        }
    }

    @ViewBuilder private var slider: some View {
        if let step {
            Slider(value: binding, in: range, step: step, onEditingChanged: editingChanged)
        } else {
            Slider(value: binding, in: range, onEditingChanged: editingChanged)
        }
    }

    private var binding: Binding<Double> {
        Binding(
            get: { (draft ?? value).clamped(to: range) },
            set: { newValue in
                draft = newValue
                if let onChange { throttler.call { onChange(newValue) } }
                if !editing { settle(newValue) }
            }
        )
    }

    private func editingChanged(_ began: Bool) {
        editing = began
        if began {
            settleTask?.cancel()
            if draft == nil { draft = value.clamped(to: range) }
        } else if let final = draft {
            settle(final)
        }
    }

    /// Commits the final value (after the throttle flushed) and drops the draft once the source caught up.
    private func settle(_ final: Double) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            if Task.isCancelled { return }
            onCommit?(final)
            try? await Task.sleep(for: .milliseconds(450))
            if Task.isCancelled { return }
            draft = nil
        }
    }
}

/// A labelled LiveSlider row for grouped forms.
struct SliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var width: CGFloat = 200
    let format: (Double) -> String
    var onChange: ((Double) -> Void)?
    var onCommit: ((Double) -> Void)?

    var body: some View {
        LabeledContent(title) {
            LiveSlider(value: value, range: range, step: step, format: format, onChange: onChange, onCommit: onCommit)
                .frame(width: width + 68)
        }
    }
}

// MARK: - Copy helpers

/// Button copying text to the clipboard with a short "copied" confirmation.
struct CopyButton: View {
    var title: String?
    let text: () -> String
    @State private var copied = false

    init(_ title: String? = nil, text: @escaping () -> String) {
        self.title = title
        self.text = text
    }

    var body: some View {
        Button {
            Pasteboard.copy(text())
            copied = true
        } label: {
            if let title {
                Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
            } else {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 16)
            }
        }
        .help("Copy to clipboard")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }
}

/// Label/value rows in a two-column grid; clicking a value copies it.
struct InfoGrid: View {
    let rows: [InfoRow]
    @State private var copiedIndex: Int?
    @State private var hoveredIndex: Int?

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                GridRow {
                    Text(row.label)
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    Button {
                        Pasteboard.copy(row.value)
                        copiedIndex = index
                    } label: {
                        HStack(spacing: 6) {
                            Text(row.value)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if copiedIndex == index {
                                Image(systemName: "checkmark").foregroundStyle(.green)
                            } else if hoveredIndex == index {
                                Image(systemName: "doc.on.doc").foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Click to copy")
                    .onHover { inside in
                        if inside { hoveredIndex = index } else if hoveredIndex == index { hoveredIndex = nil }
                    }
                }
            }
        }
        .task(id: copiedIndex) {
            guard copiedIndex != nil else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copiedIndex = nil
        }
    }
}

// MARK: - Text boxes

/// Read-only, selectable monospaced text in a bordered scroll box.
struct MonospacedTextBox: View {
    let text: String
    var height: CGFloat = 160
    var fontSize: CGFloat = 11

    var body: some View {
        ScrollView(.vertical) {
            Text(text)
                .font(.system(size: fontSize, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(8)
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// MARK: - Permissions

/// Status row for a privacy permission with a request button.
struct PermissionRow: View {
    let title: String
    let granted: Bool
    let explanation: String
    let requestTitle: String
    let request: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(granted ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(granted ? "Granted" : explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !granted {
                Button(requestTitle, action: request)
            }
        }
    }
}

// MARK: - Display pickers

/// Picker over known displays with an optional "nil" choice (e.g. "Display under the mouse" / "Any display").
struct DisplayKeyPicker: View {
    let title: String
    @Binding var selection: DisplayKey?
    var nilLabel: String?
    let displays: [KnownDisplay]

    var body: some View {
        Picker(title, selection: $selection) {
            if let nilLabel {
                Text(nilLabel).tag(DisplayKey?.none)
            }
            ForEach(displays) { display in
                Text(display.menuLabel).tag(Optional(display.key))
            }
        }
    }
}

// MARK: - Sidebar icon

/// System Settings–style coloured rounded-square icon.
struct SidebarIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(color.gradient))
    }
}

// MARK: - Hosting window

/// Weak reference to the window hosting a SwiftUI view.
final class HostWindowBox {
    weak var window: NSWindow?

    /// True while the hosting window is on screen and not fully covered (true when unknown).
    var isVisible: Bool {
        guard let window else { return true }
        return window.isVisible && window.occlusionState.contains(.visible)
    }
}

/// Invisible view that records its window into a HostWindowBox.
struct HostWindowReader: NSViewRepresentable {
    let box: HostWindowBox

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.box = box
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.box = box
        if let window = nsView.window { box.window = window }
    }

    final class ReaderView: NSView {
        var box: HostWindowBox?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }
}

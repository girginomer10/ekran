import AppKit
import SwiftUI
import EkranCore

/// SwiftUI wrapper around `ShortcutRecorderView`.
struct ShortcutRecorder: NSViewRepresentable {
    @Binding var combo: KeyCombo?

    func makeNSView(context: Context) -> ShortcutRecorderView {
        let view = ShortcutRecorderView()
        view.combo = combo
        view.onChange = { combo = $0 }
        return view
    }

    func updateNSView(_ view: ShortcutRecorderView, context: Context) {
        view.onChange = { combo = $0 }
        if !view.isRecording, view.combo != combo {
            view.combo = combo
        }
    }

    static func dismantleNSView(_ view: ShortcutRecorderView, coordinator: ()) {
        view.cancelRecording()
    }
}

/// Click-to-record shortcut field.
///
/// Clicking enters recording mode (global hotkeys are suspended through `KeyboardServicing.isRecordingShortcut`).
/// The next key press with ⌘, ⌥ or ⌃ (or any function key, with or without modifiers) becomes the shortcut.
/// Esc cancels, Delete clears. Recording always ends — and global hotkeys resume — when the view loses focus,
/// its window resigns key or the view leaves the window.
final class ShortcutRecorderView: NSView {
    var combo: KeyCombo? {
        didSet {
            guard oldValue != combo else { return }
            refresh()
        }
    }

    var onChange: ((KeyCombo?) -> Void)?

    private(set) var isRecording = false
    private var heldModifiers: NSEvent.ModifierFlags = []
    private var hint: String?
    private var hoveringClearButton = false
    private weak var observedWindow: NSWindow?

    /// kVK_F1 … kVK_F20.
    private static let functionKeyCodes: Set<UInt16> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
    ]
    private static let escapeKey: UInt16 = 0x35
    private static let deleteKeys: Set<UInt16> = [0x33, 0x75]
    private static let startKeys: Set<UInt16> = [0x31, 0x24, 0x4C]
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        focusRingType = .exterior
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Keyboard shortcut")
        setAccessibilityHelp("Click to record a new shortcut. Press Escape to cancel or Delete to clear.")
        updateAccessibilityValue()
    }

    // MARK: Geometry

    override var intrinsicContentSize: NSSize { NSSize(width: 150, height: 24) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6).fill()
    }

    private var showsClearButton: Bool { combo != nil && !isRecording }

    private var clearButtonRect: NSRect {
        NSRect(x: bounds.maxX - 20, y: bounds.midY - 7, width: 14, height: 14)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveringClearButton {
            hoveringClearButton = false
            needsDisplay = true
        }
    }

    private func updateHover(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hovering = showsClearButton && clearButtonRect.insetBy(dx: -3, dy: -3).contains(point)
        if hovering != hoveringClearButton {
            hoveringClearButton = hovering
            needsDisplay = true
        }
    }

    // MARK: Drawing

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        let fill = isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.14) : NSColor.controlBackgroundColor
        fill.setFill()
        path.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = 1
        path.stroke()

        let (text, color, weight) = displayText()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        let string = NSAttributedString(string: text, attributes: attributes)
        var textRect = bounds.insetBy(dx: 8, dy: 0)
        if showsClearButton { textRect.size.width -= 14 }
        let height = string.size().height
        string.draw(in: NSRect(x: textRect.minX, y: bounds.midY - height / 2, width: textRect.width, height: height))

        if showsClearButton, let symbol = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear shortcut") {
            let tint: NSColor = hoveringClearButton ? .secondaryLabelColor : .tertiaryLabelColor
            let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
            let image = symbol.withSymbolConfiguration(configuration) ?? symbol
            image.draw(in: clearButtonRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    private func displayText() -> (String, NSColor, NSFont.Weight) {
        if isRecording {
            if !heldModifiers.isEmpty { return (Self.symbols(for: heldModifiers) + "…", .labelColor, .medium) }
            return (hint ?? "Type shortcut…", .secondaryLabelColor, .regular)
        }
        if let combo { return (combo.displayString, .labelColor, .medium) }
        return ("Record Shortcut", .placeholderTextColor, .regular)
    }

    private static func symbols(for flags: NSEvent.ModifierFlags) -> String {
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text
    }

    private func refresh() {
        needsDisplay = true
        updateAccessibilityValue()
    }

    private func updateAccessibilityValue() {
        if isRecording {
            setAccessibilityValue("Recording")
        } else {
            setAccessibilityValue(combo?.displayString ?? "None")
        }
    }

    // MARK: Recording

    func startRecording() {
        guard !isRecording, let window else { return }
        if window.firstResponder !== self, !window.makeFirstResponder(self) { return }
        isRecording = true
        heldModifiers = []
        hint = nil
        Services.keyboard?.isRecordingShortcut = true
        SettingsLog.debug("Shortcut recording started")
        refresh()
    }

    /// Ends recording without changing the shortcut. Always resumes global hotkeys.
    func cancelRecording() {
        finishRecording()
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        heldModifiers = []
        hint = nil
        Services.keyboard?.isRecordingShortcut = false
        refresh()
    }

    private func commit(_ newCombo: KeyCombo?) {
        combo = newCombo
        onChange?(newCombo)
        SettingsLog.info(newCombo.map { "Recorded shortcut \($0.displayString)" } ?? "Cleared shortcut")
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if showsClearButton, clearButtonRect.insetBy(dx: -3, dy: -3).contains(point) {
            commit(nil)
            return
        }
        if isRecording { finishRecording() } else { startRecording() }
    }

    override func keyDown(with event: NSEvent) {
        if isRecording {
            handleRecordingKey(event)
            return
        }
        if Self.startKeys.contains(event.keyCode), event.modifierFlags.intersection(Self.relevantModifiers).isEmpty {
            startRecording()
        } else if Self.deleteKeys.contains(event.keyCode), combo != nil {
            commit(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    /// Key equivalents (⌘W, ⌘Q, ⌘,…) reach views before keyDown — capture them while recording.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        handleRecordingKey(event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        if isRecording {
            heldModifiers = event.modifierFlags.intersection(Self.relevantModifiers)
            if !heldModifiers.isEmpty { hint = nil }
            refresh()
        }
        super.flagsChanged(with: event)
    }

    private func handleRecordingKey(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let flags = event.modifierFlags.intersection(Self.relevantModifiers)
        let code = event.keyCode
        if code == Self.escapeKey && flags.isEmpty {
            finishRecording()
            return
        }
        if Self.deleteKeys.contains(code) && flags.isEmpty {
            finishRecording()
            commit(nil)
            return
        }
        let isFunctionKey = Self.functionKeyCodes.contains(code)
        let hasCommandModifier = !flags.intersection([.command, .control, .option]).isEmpty
        guard isFunctionKey || hasCommandModifier else {
            // Plain keys and Shift-only combinations would break normal typing system-wide.
            hint = flags.contains(.shift) ? "Add ⌘, ⌥ or ⌃" : "Hold ⌘, ⌥ or ⌃"
            NSSound.beep()
            refresh()
            return
        }
        let newCombo = KeyCombo(keyCode: UInt32(code), modifiers: KeyCombo.carbonModifiers(fromCocoa: event.modifierFlags.rawValue))
        finishRecording()
        commit(newCombo)
    }

    // MARK: Focus & lifecycle

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        finishRecording()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observedWindow)
            self.observedWindow = nil
        }
        if newWindow == nil { finishRecording() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        observedWindow = window
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        finishRecording()
    }

    override func accessibilityPerformPress() -> Bool {
        if isRecording { finishRecording() } else { startRecording() }
        return true
    }
}

import AppKit
import EkranCore

/// Click-Through explanations: clicks pass through the PIP window, so its own controls (dragging, resizing, the
/// context menu) are out of reach. "Don’t show this again" in either explanation suppresses both for good.
enum ClickThroughWarning {
    private static let suppressedKey = "EkranStream.ClickThroughWarningSuppressed"
    private static var isPresenting = false

    static var isSuppressed: Bool { UserDefaults.standard.bool(forKey: suppressedKey) }

    static func suppress() {
        UserDefaults.standard.set(true, forKey: suppressedKey)
    }

    static let howToUndo = "To turn Click-Through off again (or to close the window), use the Picture in Picture controls in the Ekran menu bar menu."

    /// Asks before Click-Through is turned on from the window's own context menu. True to go ahead (also when the
    /// question is suppressed); false when cancelled (Esc) or while another confirmation is open.
    ///
    /// Runs an app-modal alert: call it from the main RUN LOOP (MainRunLoop.perform, a Timer), never from a
    /// DispatchQueue.main block. Inside a main-queue block the modal session would hold up every other main-queue
    /// job (frames, capture starts, hotkeys, display refreshes, revert countdowns) until the alert closes.
    static func confirmTurningOn() -> Bool {
        if isSuppressed { return true }
        guard !isPresenting else { return false }
        isPresenting = true
        defer { isPresenting = false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Turn On Click-Through?"
        alert.informativeText = "Clicks will pass through this Picture in Picture window to whatever is behind it, so its menu can no longer be opened by right-clicking. \(howToUndo)"
        alert.addButton(withTitle: "Turn On Click-Through").keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t show this again"
        // The user just picked this in the window's menu, so the question may come to the front.
        NSApp.activate()
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        // Persist "Don’t show this again" only on confirmation, so cancelling never suppresses future warnings.
        if confirmed, alert.suppressionButton?.state == .on { suppress() }
        return confirmed
    }
}

/// Shown next to a PIP window that opened with Click-Through on: the window itself cannot be clicked, so this explains
/// why and offers to turn Click-Through off.
///
/// Non-modal and non-activating: it never activates Ekran and never becomes key, so the frontmost app keeps focus and
/// the keyboard, and nothing waits for it. PIPs opened by rules, the command line or links get the same notice, and
/// its buttons take the first click while Ekran is in the background. It is a child window of the PIP window: it
/// stays above it and moves, hides and closes with it. Main thread only.
final class ClickThroughNotice: NSObject {
    /// "Turn Off Click-Through" was clicked (the notice has closed and `onClose` has run).
    var onTurnOff: (() -> Void)?
    /// The notice closed from one of its buttons (not when `close()` is called).
    var onClose: (() -> Void)?

    private let window: NoticePanel
    private let suppressCheckbox = FirstClickButton(checkboxWithTitle: "Don’t show this again", target: nil, action: nil)
    private weak var parent: NSWindow?
    private var isClosed = false

    private static let width: CGFloat = 340
    private static let cornerRadius: CGFloat = 12
    private static let insets = NSEdgeInsets(top: 14, left: 16, bottom: 12, right: 16)
    private static let iconWidth: CGFloat = 24
    private static let iconSpacing: CGFloat = 10
    /// Distance from the PIP window and from the screen edges.
    private static let gap: CGFloat = 8

    init(windowTitle: String) {
        window = NoticePanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        configureWindow()
        let message = "Clicks pass through “\(windowTitle)” to whatever is behind it, so the window can’t be moved, resized or right-clicked. You can also turn Click-Through off (or close the window) later from the Picture in Picture controls in the Ekran menu bar menu."
        let content = makeContent(message: message)
        content.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: ceil(content.fittingSize.height))
        window.contentView = Self.background(size: size, content: content)
        window.setContentSize(size)
        window.invalidateShadow()
    }

    /// Shows the notice above `parent` (the PIP window) without activating Ekran or taking key status.
    func show(attachedTo parent: NSWindow) {
        guard !isClosed else { return }
        self.parent = parent
        matchParent()
        window.alphaValue = 0
        window.orderFrontRegardless()
        parent.addChildWindow(window, ordered: .above)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            window.animator().alphaValue = 1
        }
        announce()
    }

    /// Follows the PIP window's level and Spaces behavior (Always on Top, Show on All Spaces) and its position.
    func matchParent() {
        guard !isClosed, let parent else { return }
        window.level = parent.level
        window.collectionBehavior = parent.collectionBehavior.union(.ignoresCycle)
        reposition()
    }

    /// Centered above the PIP window, below it when there is no room above, else over its top edge; always inside
    /// the visible frame of the PIP window's screen.
    func reposition() {
        guard !isClosed, let parent else { return }
        let size = window.frame.size
        let pip = parent.frame
        let screen = parent.screen ?? NSScreen.screens.first { $0.frame.intersects(pip) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? pip.insetBy(dx: -size.width, dy: -size.height)
        var origin = NSPoint(x: pip.midX - size.width / 2, y: pip.maxY + Self.gap)
        if origin.y + size.height > visible.maxY - Self.gap {
            origin.y = pip.minY - Self.gap - size.height
            if origin.y < visible.minY + Self.gap {
                origin.y = pip.maxY - Self.gap - size.height
            }
        }
        origin.x = min(max(origin.x, visible.minX + Self.gap), visible.maxX - Self.gap - size.width)
        origin.y = min(max(origin.y, visible.minY + Self.gap), visible.maxY - Self.gap - size.height)
        window.setFrameOrigin(NSPoint(x: origin.x.rounded(), y: origin.y.rounded()))
    }

    /// Removes the notice without running `onClose`. Idempotent.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        parent?.removeChildWindow(window)
        parent = nil
        window.orderOut(nil)
        window.close()
    }

    // MARK: Actions

    @objc private func turnOff(_ sender: Any?) {
        guard !isClosed else { return }
        // The handlers release this notice.
        withExtendedLifetime(self) {
            let turnOff = onTurnOff
            finish()
            turnOff?()
        }
    }

    @objc private func acknowledge(_ sender: Any?) {
        withExtendedLifetime(self) { finish() }
    }

    private func finish() {
        guard !isClosed else { return }
        if suppressCheckbox.state == .on { ClickThroughWarning.suppress() }
        let handler = onClose
        close()
        handler?()
    }

    /// VoiceOver does not move to a window that never becomes key, so read the notice out once.
    private func announce() {
        guard NSWorkspace.shared.isVoiceOverEnabled, let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: "Click-Through is on: clicks pass through the new Picture in Picture window. Turn it off from the Ekran menu bar menu.",
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Building

    private func configureWindow() {
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.isFloatingPanel = false
        // Clickable during another window's modal session, like the PIP window itself.
        window.worksWhenModal = true
        window.isMovable = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.animationBehavior = .none
        window.tabbingMode = .disallowed
        // Kept out of screen captures, like the PIP window.
        window.sharingType = .none
        window.title = "Click-Through Is On"
    }

    private func makeContent(message: String) -> NSView {
        let textWidth = Self.width - Self.insets.left - Self.insets.right - Self.iconWidth - Self.iconSpacing

        let icon = NSImageView()
        if let symbol = NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: nil) {
            icon.image = symbol.withSymbolConfiguration(.init(pointSize: 20, weight: .regular))
        }
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: Self.iconWidth).isActive = true
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let title = NSTextField(labelWithString: "Click-Through Is On")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor

        let body = NSTextField(wrappingLabelWithString: message)
        body.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        body.textColor = .secondaryLabelColor
        body.preferredMaxLayoutWidth = textWidth
        body.isSelectable = false

        suppressCheckbox.controlSize = .small
        suppressCheckbox.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let texts = NSStackView(views: [title, body, suppressCheckbox])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 4
        texts.setCustomSpacing(8, after: body)

        let header = NSStackView(views: [icon, texts])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = Self.iconSpacing

        // The notice never becomes key, so Return and Esc stay with the frontmost app: no key equivalents.
        let turnOffButton = FirstClickButton(title: "Turn Off Click-Through", target: self, action: #selector(turnOff(_:)))
        let okButton = FirstClickButton(title: "OK", target: self, action: #selector(acknowledge(_:)))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, turnOffButton, okButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [header, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = Self.insets
        let horizontalInsets = Self.insets.left + Self.insets.right
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -horizontalInsets),
            header.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -horizontalInsets),
        ])
        return stack
    }

    /// `content` pinned to all edges of a rounded, dark vibrant material view (the look of Ekran's other HUD panels).
    private static func background(size: NSSize, content: NSView) -> NSVisualEffectView {
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.maskImage = roundedMask(radius: cornerRadius)
        effect.autoresizingMask = [.width, .height]
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor),
            content.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    /// A stretchable rounded-rectangle mask (cap insets keep the corners intact at any size).
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// The notice's window: never key or main, so showing or clicking it leaves focus with the frontmost app.
private final class NoticePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click while Ekran is in the background (the notice never activates Ekran or becomes key, so
/// without this every click would only count as "activating" the window).
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

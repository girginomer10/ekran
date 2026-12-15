import AppKit
import EkranCore

/// Panel used for Picture in Picture: clicking it never activates Ekran (the user keeps working in the
/// frontmost app), it can still become key for ⌘W and its context menu, and it stays visible while
/// Ekran is in the background.
final class PIPPanel: NSPanel {
    var closeShortcutHandler: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.type == .keyDown, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            closeShortcutHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Escape must not close the PIP window by accident.
    override func cancelOperation(_ sender: Any?) {}
}

/// Menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private var handler: (() -> Void)?

    convenience init(title: String, checked: Bool = false, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(performHandler(_:)), keyEquivalent: keyEquivalent)
        self.handler = handler
        target = self
        state = checked ? .on : .off
    }

    @objc private func performHandler(_ sender: Any?) {
        handler?()
    }
}

/// Floating Picture-in-Picture window for one stream session.
final class PIPWindowController: NSObject, StreamPresenter {
    weak var delegate: StreamPresenterDelegate?
    let contentView = StreamContentView(interactive: true)

    private let panel: PIPPanel
    /// The captured display (display sessions) or the display the captured window was on: new and displaced PIP
    /// windows go to another screen when there is one.
    private var source: DisplayID
    /// Shows a single window rather than a display (only changes wording).
    private let capturesWindow: Bool
    private var options: PIPOptions
    /// Displayed source size in points (crop and option rotation applied).
    private var sourceSize: CGSize
    private var hasAppliedOptions = false
    private var isClosing = false
    private var occlusionKnown = false
    /// The notice of a window that opened with Click-Through on, and the run-loop timer that shows it.
    private var clickThroughNotice: ClickThroughNotice?
    private var clickThroughNoticeTimer: Timer?

    private static let sizePresets: [CGFloat] = [0.25, 0.5, 0.75, 1.0]
    private static let opacityPresets: [Double] = [1.0, 0.8, 0.6, 0.4]
    private static let frameRatePresets = [15, 30, 60, 120]
    private static let rotationPresets = [0, 90, 180, 270]
    private static let screenMargin: CGFloat = 20
    private static let minimumInitialWidth: CGFloat = 320

    init(title: String, source: DisplayID, sourceSize: CGSize, options: PIPOptions, cascadeIndex: Int, capturesWindow: Bool) {
        let size = sourceSize.isUsable ? sourceSize : CGSize(width: 1920, height: 1080)
        let style = PIPWindowController.styleMask(borderless: options.borderless)
        let frame = PIPWindowController.initialFrame(sourceSize: size, options: options, style: style,
                                                     source: source, cascadeIndex: cascadeIndex)
        self.source = source
        self.capturesWindow = capturesWindow
        self.options = options
        self.sourceSize = size
        panel = PIPPanel(contentRect: NSPanel.contentRect(forFrameRect: frame, styleMask: style),
                         styleMask: style, backing: .buffered, defer: false)
        super.init()
        configure(title: title)
    }

    private func configure(title: String) {
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.worksWhenModal = true
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.backgroundColor = .black
        panel.hasShadow = true
        panel.tabbingMode = .disallowed
        panel.contentView = contentView
        panel.delegate = self
        panel.closeShortcutHandler = { [weak self] in self?.panel.close() }
        contentView.onDoubleClick = { [weak self] in self?.requestOptions { $0.borderless.toggle() } }
        contentView.onClose = { [weak self] in self?.panel.close() }
        contentView.menuProvider = { [weak self] in self?.makeContextMenu() }
    }

    // MARK: StreamPresenter

    var availablePixelSize: CGSize {
        let size = contentView.bounds.size
        let scale = panel.backingScaleFactor
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    var isHidden: Bool {
        panel.isMiniaturized || (occlusionKnown && !panel.occlusionState.contains(.visible))
    }

    func show() {
        panel.orderFrontRegardless()
        if options.clickThrough, !ClickThroughWarning.isSuppressed {
            // Opened with Click-Through already on (e.g. from the default options): the window cannot be clicked, so a
            // notice next to it explains that once the window is on screen. The notice is non-modal and never takes
            // focus, so a menu action, the CLI, a rule or a link that opened the window is never held up.
            clickThroughNoticeTimer?.invalidate()
            clickThroughNoticeTimer = MainRunLoop.schedule(after: 0.3, inModes: [.common]) { [weak self] in
                self?.showClickThroughNotice()
            }
        }
    }

    func apply(options newOptions: PIPOptions, sourceSize newSourceSize: CGSize) {
        let previous = options
        let isFirst = !hasAppliedOptions
        hasAppliedOptions = true
        options = newOptions
        let resolvedSize = newSourceSize.isUsable ? newSourceSize : sourceSize
        let aspectChanged = !resolvedSize.hasSameAspect(as: sourceSize)
        sourceSize = resolvedSize

        panel.level = newOptions.alwaysOnTop ? .floating : .normal
        panel.alphaValue = CGFloat(newOptions.opacity)
        panel.ignoresMouseEvents = newOptions.clickThrough
        panel.collectionBehavior = newOptions.showOnAllSpaces
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.managed, .fullScreenAuxiliary]
        if isFirst || previous.borderless != newOptions.borderless {
            applyBorderless(newOptions.borderless)
        }
        contentView.hoverControlsEnabled = newOptions.borderless
        contentView.videoView.rotation = newOptions.rotation
        contentView.videoView.flipHorizontal = newOptions.flipHorizontal
        contentView.videoView.flipVertical = newOptions.flipVertical
        // Without the aspect constraint the window can take any shape; the picture then fills it.
        contentView.videoView.keepsAspectRatio = newOptions.keepAspectRatio

        let keepTurnedOn = newOptions.keepAspectRatio && !previous.keepAspectRatio
        applyAspectConstraint(conformSize: !isFirst && newOptions.keepAspectRatio && (aspectChanged || keepTurnedOn))

        if newOptions.clickThrough {
            clickThroughNotice?.matchParent()
        } else {
            // Turned off (from the notice, the menu or Settings): nothing left to explain.
            dismissClickThroughNotice()
        }
    }

    func setTitle(_ title: String) {
        panel.title = title
    }

    func sourceDisplayDidChange(_ display: DisplayID) {
        source = display
    }

    func displayConfigurationDidChange() {
        guard !isClosing else { return }
        // Screen frames changed (and the window may move below): keep the notice on screen next to the window.
        defer { clickThroughNotice?.reposition() }
        let frame = panel.frame
        let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
        guard !onScreen, let screen = Self.preferredScreen(excluding: source) else { return }
        let visible = screen.visibleFrame
        var moved = frame
        moved.origin = NSPoint(x: visible.maxX - frame.width - Self.screenMargin, y: visible.minY + Self.screenMargin)
        panel.setFrame(constrainedToVisibleFrame(moved), display: true)
        // The new screen may be smaller: shrink to fit if needed.
        setContentSize(panel.contentRect(forFrameRect: panel.frame).size)
    }

    func close() {
        dismissClickThroughNotice()
        let alreadyClosing = isClosing
        isClosing = true
        if !alreadyClosing {
            panel.orderOut(nil)
            panel.close()
        }
        panel.delegate = nil
        panel.closeShortcutHandler = nil
        contentView.onDoubleClick = nil
        contentView.onClose = nil
        contentView.menuProvider = nil
        contentView.videoView.clear()
    }

    // MARK: Window chrome & size

    static func styleMask(borderless: Bool) -> NSWindow.StyleMask {
        borderless
            ? [.borderless, .resizable, .nonactivatingPanel]
            : [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel]
    }

    /// Source size × initialScale (at least 320 pt wide), at the bottom-right corner of a display other
    /// than the source when possible. Returns a frame rect.
    static func initialFrame(sourceSize: CGSize, options: PIPOptions, style: NSWindow.StyleMask,
                             source: DisplayID, cascadeIndex: Int) -> NSRect {
        let aspect = sourceSize.aspectRatio > 0 ? sourceSize.aspectRatio : 16.0 / 9.0
        var width = max(minimumInitialWidth, sourceSize.width * CGFloat(options.initialScale))
        var height = width / aspect
        let probe = NSRect(x: 0, y: 0, width: 400, height: 400)
        let probeFrame = NSPanel.frameRect(forContentRect: probe, styleMask: style)
        let chromeWidth = probeFrame.width - probe.width
        let chromeHeight = probeFrame.height - probe.height
        guard let screen = preferredScreen(excluding: source) else {
            return NSRect(x: 100, y: 100, width: (width + chromeWidth).rounded(), height: (height + chromeHeight).rounded())
        }
        let visible = screen.visibleFrame
        let fit = max(0.1, min(1, (visible.width * 0.9 - chromeWidth) / width, (visible.height * 0.9 - chromeHeight) / height))
        width = (width * fit).rounded()
        height = (height * fit).rounded()
        let frameSize = NSSize(width: width + chromeWidth, height: height + chromeHeight)
        let offset = CGFloat(cascadeIndex % 8) * 28
        var origin = NSPoint(x: visible.maxX - frameSize.width - screenMargin - offset,
                             y: visible.minY + screenMargin + offset)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - frameSize.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - frameSize.height)
        return NSRect(origin: origin, size: frameSize)
    }

    /// Prefers a physical (non-virtual) display other than the source, then the display under the mouse,
    /// then the primary display.
    static func preferredScreen(excluding source: DisplayID) -> NSScreen? {
        let screens = NSScreen.screens
        let mouseID = NSScreen.underMouse?.displayID
        let primary = screens.first
        let candidates = screens.filter { $0.displayID != nil && $0.displayID != source }
        func score(_ screen: NSScreen) -> Int {
            guard let id = screen.displayID else { return 0 }
            var value = 0
            if !DisplayQuery.isInvisibleVirtual(id) { value += 4 }
            if id == mouseID { value += 2 }
            if screen == primary { value += 1 }
            return value
        }
        if let best = candidates.max(by: { score($0) < score($1) }) { return best }
        return NSScreen.screen(for: source) ?? primary
    }

    private func applyBorderless(_ borderless: Bool) {
        let style = Self.styleMask(borderless: borderless)
        guard panel.styleMask != style else { return }
        let contentRect = panel.contentRect(forFrameRect: panel.frame)
        panel.styleMask = style
        panel.setFrame(constrainedToVisibleFrame(panel.frameRect(forContentRect: contentRect)), display: true)
        panel.hasShadow = true
        panel.invalidateShadow()
    }

    private func applyAspectConstraint(conformSize: Bool) {
        let aspect = sourceSize.aspectRatio
        if options.keepAspectRatio, aspect > 0 {
            panel.contentAspectRatio = sourceSize
            contentView.aspectRatioForResize = aspect
            let minWidth = min(max(160, 60 * aspect), 480)
            let minSize = NSSize(width: minWidth.rounded(), height: max(40, (minWidth / aspect).rounded()))
            panel.contentMinSize = minSize
            contentView.minimumContentSize = minSize
            if conformSize { conformContentToAspect(aspect) }
        } else {
            // Setting resize increments clears the aspect-ratio constraint.
            panel.contentResizeIncrements = NSSize(width: 1, height: 1)
            contentView.aspectRatioForResize = nil
            let minSize = NSSize(width: 160, height: 90)
            panel.contentMinSize = minSize
            contentView.minimumContentSize = minSize
        }
    }

    /// Reshapes the window to `aspect` while keeping roughly the same area (e.g. after a 90° rotation).
    private func conformContentToAspect(_ aspect: CGFloat) {
        let current = panel.contentRect(forFrameRect: panel.frame).size
        let area = max(current.width * current.height, 1)
        let width = (area * aspect).squareRoot()
        setContentSize(NSSize(width: width, height: width / aspect))
    }

    private func resize(toSourceFraction fraction: CGFloat) {
        setContentSize(NSSize(width: sourceSize.width * fraction, height: sourceSize.height * fraction))
    }

    private var currentSourceFraction: CGFloat {
        guard sourceSize.width > 0 else { return 0 }
        return panel.contentRect(forFrameRect: panel.frame).width / sourceSize.width
    }

    /// Sets the content size (fitted to the screen), keeping the top-left corner in place.
    private func setContentSize(_ requested: NSSize) {
        let size = fittedContentSize(requested)
        let current = panel.contentRect(forFrameRect: panel.frame)
        let content = NSRect(x: current.minX, y: current.maxY - size.height, width: size.width, height: size.height)
        panel.setFrame(constrainedToVisibleFrame(panel.frameRect(forContentRect: content)), display: true)
    }

    /// Grows `size` to the minimum content size and shrinks it (keeping its aspect ratio) so the whole
    /// window fits the visible frame of its screen.
    private func fittedContentSize(_ size: NSSize) -> NSSize {
        guard size.isUsable else { return panel.contentRect(forFrameRect: panel.frame).size }
        var result = size
        let minSize = panel.contentMinSize
        if minSize.width > 0, minSize.height > 0 {
            let grow = max(minSize.width / result.width, minSize.height / result.height, 1)
            result = NSSize(width: result.width * grow, height: result.height * grow)
        }
        if let visible = (bestScreen(for: panel.frame) ?? NSScreen.main)?.visibleFrame {
            let chrome = chromeSize()
            let shrink = max(0.1, min((visible.width - chrome.width) / result.width, (visible.height - chrome.height) / result.height, 1))
            result = NSSize(width: result.width * shrink, height: result.height * shrink)
        }
        return NSSize(width: result.width.rounded(), height: result.height.rounded())
    }

    private func chromeSize() -> NSSize {
        let probe = NSRect(x: 0, y: 0, width: 400, height: 400)
        let frame = panel.frameRect(forContentRect: probe)
        return NSSize(width: frame.width - probe.width, height: frame.height - probe.height)
    }

    private func bestScreen(for frame: NSRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            let ia = a.frame.intersection(frame), ib = b.frame.intersection(frame)
            return ia.width * ia.height < ib.width * ib.height
        }.flatMap { $0.frame.intersects(frame) ? $0 : nil } ?? panel.screen
    }

    private func constrainedToVisibleFrame(_ frame: NSRect) -> NSRect {
        guard let visible = (bestScreen(for: frame) ?? NSScreen.main)?.visibleFrame else { return frame }
        var result = frame
        if result.maxX > visible.maxX { result.origin.x = visible.maxX - result.width }
        if result.minX < visible.minX { result.origin.x = visible.minX }
        if result.maxY > visible.maxY { result.origin.y = visible.maxY - result.height }
        if result.minY < visible.minY { result.origin.y = visible.minY }
        return result
    }

    // MARK: Options from the window UI

    private func requestOptions(_ change: (inout PIPOptions) -> Void) {
        guard !isClosing else { return }
        var updated = options
        change(&updated)
        guard updated != options else { return }
        delegate?.presenter(self, didRequest: updated)
    }

    /// "Click-Through…" in the context menu. Runs from the main run loop (see makeContextMenu): the confirmation is an
    /// app-modal alert.
    private func confirmClickThrough() {
        guard !isClosing else { return }
        if options.clickThrough {
            requestOptions { $0.clickThrough = false }
            return
        }
        guard ClickThroughWarning.confirmTurningOn() else { return }
        // The window may have closed, or Click-Through may already have been turned on, while the alert was open.
        guard !isClosing, !options.clickThrough else { return }
        requestOptions { $0.clickThrough = true }
        if options.clickThrough {
            Log.info(StreamLog.category, "Click-through enabled for \(panel.title)")
        }
    }

    /// The window opened with Click-Through on: a notice next to it says so and offers to turn it off (unless
    /// suppressed). Never modal and never key, so whatever opened the window and the frontmost app carry on.
    private func showClickThroughNotice() {
        clickThroughNoticeTimer = nil
        guard !isClosing, options.clickThrough, !ClickThroughWarning.isSuppressed, clickThroughNotice == nil,
              panel.isVisible
        else { return }
        let notice = ClickThroughNotice(windowTitle: panel.title)
        notice.onTurnOff = { [weak self] in
            guard let self else { return }
            self.requestOptions { $0.clickThrough = false }
            Log.info(StreamLog.category, "Click-through turned off for \(self.panel.title) from the opening notice")
        }
        notice.onClose = { [weak self, weak notice] in
            guard let self, let notice, self.clickThroughNotice === notice else { return }
            self.clickThroughNotice = nil
        }
        clickThroughNotice = notice
        notice.show(attachedTo: panel)
        Log.debug(StreamLog.category, "Click-through notice shown for \(panel.title)")
    }

    private func dismissClickThroughNotice() {
        clickThroughNoticeTimer?.invalidate()
        clickThroughNoticeTimer = nil
        clickThroughNotice?.close()
        clickThroughNotice = nil
    }

    // MARK: Context menu

    private func makeContextMenu() -> NSMenu? {
        guard !isClosing else { return nil }
        let menu = NSMenu(title: "Picture in Picture")
        menu.autoenablesItems = false

        if let status = delegate?.presenterStatusText(self), !status.isEmpty {
            let header = NSMenuItem(title: status, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }

        let fraction = currentSourceFraction
        menu.addItem(submenu("Size", Self.sizePresets.map { preset in
            ActionMenuItem(title: "\(Int((preset * 100).rounded()))%", checked: abs(fraction - preset) < 0.015) { [weak self] in
                self?.resize(toSourceFraction: preset)
            }
        }))
        menu.addItem(submenu("Opacity", Self.opacityPresets.map { preset in
            ActionMenuItem(title: "\(Int((preset * 100).rounded()))%", checked: abs(options.opacity - preset) < 0.005) { [weak self] in
                self?.requestOptions { $0.opacity = preset }
            }
        }))
        menu.addItem(submenu("Frame Rate", Self.frameRatePresets.map { fps in
            ActionMenuItem(title: "\(fps) fps", checked: options.frameRate == fps) { [weak self] in
                self?.requestOptions { $0.frameRate = fps }
            }
        }))
        menu.addItem(submenu("Rotate", Self.rotationPresets.map { degrees in
            ActionMenuItem(title: "\(degrees)°", checked: options.rotation == degrees) { [weak self] in
                self?.requestOptions { $0.rotation = degrees }
            }
        }))
        menu.addItem(submenu("Crop", CropPreset.allCases.map { preset in
            ActionMenuItem(title: preset.title(forWindow: capturesWindow), checked: options.crop.isApproximately(preset.rect)) { [weak self] in
                self?.requestOptions { $0.crop = preset.rect }
            }
        }))

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Always on Top", checked: options.alwaysOnTop) { [weak self] in
            self?.requestOptions { $0.alwaysOnTop.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Show on All Spaces", checked: options.showOnAllSpaces) { [weak self] in
            self?.requestOptions { $0.showOnAllSpaces.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Click-Through…", checked: options.clickThrough) { [weak self] in
            // Ask once the menu has finished tracking (.default mode), from the run loop rather than a main-queue
            // block: the confirmation is an app-modal alert, which inside a DispatchQueue.main block would hold up
            // every other main-queue job (frames, capture starts, hotkeys, display refreshes) until it closes.
            MainRunLoop.perform { self?.confirmClickThrough() }
        })
        menu.addItem(ActionMenuItem(title: "Show Cursor", checked: options.showsCursor) { [weak self] in
            self?.requestOptions { $0.showsCursor.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Keep Aspect Ratio", checked: options.keepAspectRatio) { [weak self] in
            self?.requestOptions { $0.keepAspectRatio.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Borderless", checked: options.borderless) { [weak self] in
            self?.requestOptions { $0.borderless.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Capture at Native Resolution", checked: options.captureAtNativeResolution) { [weak self] in
            self?.requestOptions { $0.captureAtNativeResolution.toggle() }
        })

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Flip Horizontally", checked: options.flipHorizontal) { [weak self] in
            self?.requestOptions { $0.flipHorizontal.toggle() }
        })
        menu.addItem(ActionMenuItem(title: "Flip Vertically", checked: options.flipVertical) { [weak self] in
            self?.requestOptions { $0.flipVertical.toggle() }
        })

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Close", keyEquivalent: "w") { [weak self] in
            self?.panel.close()
        })
        return menu
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        items.forEach { menu.addItem($0) }
        item.submenu = menu
        return item
    }
}

extension PIPWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard !isClosing else { return }
        isClosing = true
        dismissClickThroughNotice()
        contentView.videoView.clear()
        delegate?.presenterDidRequestClose(self)
    }

    func windowDidResize(_ notification: Notification) {
        clickThroughNotice?.reposition()
        delegate?.presenterAvailableSizeDidChange(self)
    }

    func windowDidMove(_ notification: Notification) {
        // The notice moves along as a child window; this keeps it on screen when the window moved to another display.
        clickThroughNotice?.reposition()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        delegate?.presenterAvailableSizeDidChange(self)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        delegate?.presenterAvailableSizeDidChange(self)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        delegate?.presenterVisibilityDidChange(self)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        delegate?.presenterVisibilityDidChange(self)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        occlusionKnown = true
        delegate?.presenterVisibilityDidChange(self)
    }
}

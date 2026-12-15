import AppKit
import QuartzCore

/// Layer-hosting view that shows captured frames aspect-fit on black (or stretched to fill), with rotation and
/// flips applied as layer transforms (no extra GPU passes).
final class VideoView: NSView {
    /// Receives IOSurface contents from FrameRelay.
    let videoLayer = CALayer()
    private let rootLayer = CALayer()

    /// true: aspect-fit on black; false: stretch the picture over the whole view.
    var keepsAspectRatio = true {
        didSet {
            guard oldValue != keepsAspectRatio else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.contentsGravity = keepsAspectRatio ? .resizeAspect : .resize
            CATransaction.commit()
        }
    }

    /// Clockwise rotation in degrees (0/90/180/270).
    var rotation = 0 {
        didSet { if oldValue != rotation { updateLayerGeometry() } }
    }
    /// Mirror left-right as seen on screen (applied after the rotation).
    var flipHorizontal = false {
        didSet { if oldValue != flipHorizontal { updateLayerGeometry() } }
    }
    /// Mirror top-bottom as seen on screen (applied after the rotation).
    var flipVertical = false {
        didSet { if oldValue != flipVertical { updateLayerGeometry() } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let noAnimation: [String: CAAction] = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull(),
            "frame": NSNull(), "hidden": NSNull(), "sublayers": NSNull(),
        ]
        rootLayer.backgroundColor = CGColor.black
        rootLayer.masksToBounds = true
        rootLayer.actions = noAnimation
        videoLayer.backgroundColor = CGColor.black
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.magnificationFilter = .linear
        videoLayer.minificationFilter = .trilinear
        videoLayer.isOpaque = true
        videoLayer.actions = noAnimation
        rootLayer.addSublayer(videoLayer)
        // Layer-hosting: set the layer first, then enable wantsLayer.
        layer = rootLayer
        wantsLayer = true
        updateLayerGeometry()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var isOpaque: Bool { true }

    /// Mouse handling belongs to the container view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    /// Removes the last frame (releases its surface).
    func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        CATransaction.commit()
    }

    private func updateLayerGeometry() {
        let bounds = self.bounds
        let sideways = rotation == 90 || rotation == 270
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = bounds
        videoLayer.bounds = CGRect(x: 0, y: 0,
                                   width: sideways ? bounds.height : bounds.width,
                                   height: sideways ? bounds.width : bounds.height)
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // The layer tree is not flipped (y up), so a negative angle turns clockwise.
        let rotate = CATransform3DMakeRotation(-CGFloat(rotation) * .pi / 180, 0, 0, 1)
        let flip = CATransform3DMakeScale(flipHorizontal ? -1 : 1, flipVertical ? -1 : 1, 1)
        // Concat(a, b) applies a first: rotate the picture, then mirror it in screen space.
        videoLayer.transform = CATransform3DConcat(rotate, flip)
        CATransaction.commit()
    }
}

/// Small corner grip shown on hover in borderless PIP windows.
private final class ResizeGripView: NSView {
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        for offset in [5.0, 9.0, 13.0] {
            let d = CGFloat(offset)
            path.move(to: NSPoint(x: bounds.maxX - d, y: bounds.minY + 4))
            path.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.minY + d))
        }
        path.stroke()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Root content view of stream windows: the video, a status placeholder and — for interactive PIP
/// windows — dragging, double-click, the context menu and hover controls for borderless mode.
final class StreamContentView: NSView {
    let videoView = VideoView(frame: .zero)
    let isInteractive: Bool

    /// Borderless PIP: show a close button and a resize grip while the mouse is over the window.
    var hoverControlsEnabled = false {
        didSet { if oldValue != hoverControlsEnabled { updateHoverControls() } }
    }
    /// Width / height to keep while resizing with the grip (nil = free resizing).
    var aspectRatioForResize: CGFloat?
    var minimumContentSize = NSSize(width: 160, height: 90)

    var onDoubleClick: (() -> Void)?
    var onClose: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    private let placeholderLabel = NSTextField(labelWithString: "")
    private let closeButton: NSButton
    private let resizeGrip = ResizeGripView(frame: .zero)
    private var trackingArea: NSTrackingArea?
    private var isHovering = false

    private static let gripSize: CGFloat = 20
    private static let resizeHotZone: CGFloat = 26

    init(interactive: Bool) {
        isInteractive = interactive
        let symbol = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")
        let configured = symbol?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, NSColor.black.withAlphaComponent(0.55)]))
        )
        closeButton = NSButton(image: configured ?? symbol ?? NSImage(), target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 270))

        wantsLayer = true
        layer?.backgroundColor = CGColor.black

        videoView.frame = bounds
        videoView.autoresizingMask = [.width, .height]
        addSubview(videoView)

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        placeholderLabel.font = .systemFont(ofSize: 13, weight: .medium)
        placeholderLabel.alignment = .center
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.maximumNumberOfLines = 2
        placeholderLabel.isHidden = true
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholderLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])

        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.imageScaling = .scaleProportionallyUpOrDown
        closeButton.toolTip = "Close"
        closeButton.target = self
        closeButton.action = #selector(closeButtonClicked(_:))
        closeButton.frame = NSRect(x: 8, y: bounds.height - 32, width: 24, height: 24)
        closeButton.autoresizingMask = [.maxXMargin, .minYMargin]
        closeButton.isHidden = true
        addSubview(closeButton)

        let grip = Self.gripSize
        resizeGrip.frame = NSRect(x: bounds.width - grip - 4, y: 4, width: grip, height: grip)
        resizeGrip.autoresizingMask = [.minXMargin, .maxYMargin]
        resizeGrip.isHidden = true
        addSubview(resizeGrip)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Let the first click on an inactive PIP window drag it right away.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isInteractive }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        if !closeButton.isHidden, closeButton.frame.contains(local) { return closeButton }
        return self
    }

    /// Shows a centered status text over the video (nil hides it).
    func setPlaceholder(_ text: String?) {
        placeholderLabel.stringValue = text ?? ""
        placeholderLabel.isHidden = (text ?? "").isEmpty
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard isInteractive, let window else { return }
        if event.modifierFlags.contains(.control) {
            // Control-click is a secondary click: show the context menu instead of dragging.
            if let menu = menuProvider?() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        if hoverControlsEnabled, resizeHotZoneRect.contains(location) {
            trackResize(with: event, in: window)
            return
        }
        window.performDrag(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isInteractive else { return nil }
        return menuProvider?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        guard isInteractive else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverControls()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverControls()
    }

    @objc private func closeButtonClicked(_ sender: Any?) {
        onClose?()
    }

    private var resizeHotZoneRect: NSRect {
        let zone = Self.resizeHotZone
        return NSRect(x: bounds.maxX - zone, y: bounds.minY, width: zone, height: zone)
    }

    private func updateHoverControls() {
        let visible = isInteractive && hoverControlsEnabled && isHovering
        closeButton.isHidden = !visible
        resizeGrip.isHidden = !visible
    }

    /// Resizes a borderless window from the bottom-right corner, keeping the top-left corner fixed.
    private func trackResize(with event: NSEvent, in window: NSWindow) {
        let startFrame = window.frame
        let startMouse = NSEvent.mouseLocation
        let aspect = aspectRatioForResize
        let minSize = minimumContentSize
        let maxSize = window.screen?.visibleFrame.size ?? NSSize(width: 10_000, height: 10_000)
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                           mode: .eventTracking) { trackedEvent, stop in
            guard let trackedEvent, trackedEvent.type == .leftMouseDragged else {
                stop.pointee = true
                return
            }
            let mouse = NSEvent.mouseLocation
            let dx = mouse.x - startMouse.x
            let dy = startMouse.y - mouse.y // dragging down grows the window
            var width = max(1, startFrame.width + dx)
            var height = max(1, startFrame.height + dy)
            if let aspect, aspect > 0 {
                if abs(dx) >= abs(dy) * aspect {
                    height = width / aspect
                } else {
                    width = height * aspect
                }
                let lower = max(minSize.width / width, minSize.height / height, 1)
                width *= lower
                height *= lower
                let upper = min(maxSize.width / width, maxSize.height / height, 1)
                width *= upper
                height *= upper
            } else {
                width = min(max(width, minSize.width), maxSize.width)
                height = min(max(height, minSize.height), maxSize.height)
            }
            let frame = NSRect(x: startFrame.minX, y: startFrame.maxY - height,
                               width: width.rounded(), height: height.rounded())
            window.setFrame(frame, display: true)
        }
    }
}

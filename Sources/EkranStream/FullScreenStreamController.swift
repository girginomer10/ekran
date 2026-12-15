import AppKit
import EkranCore

/// Borderless window that exactly covers a display, including its menu bar.
final class StreamCoverWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Never let AppKit push the window below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Covers a target display with a live stream of the source display ("teleport"): aspect-fit on black, or stretched
/// over the whole target when Keep Aspect Ratio is off, at the session's opacity.
final class FullScreenStreamController: NSObject, StreamPresenter {
    weak var delegate: StreamPresenterDelegate?
    let contentView = StreamContentView(interactive: false)

    private let window: StreamCoverWindow
    /// The display to cover, as the user chose it (physical). See `coveredDisplay(for:)` for the screen covered.
    private let target: DisplayID
    private var isClosing = false
    private var occlusionKnown = false

    init(target: DisplayID, title: String) {
        self.target = target
        window = StreamCoverWindow(contentRect: FullScreenStreamController.targetFrame(for: target),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.animationBehavior = .none
        window.canHide = false
        window.tabbingMode = .disallowed
        window.contentView = contentView
        window.delegate = self
    }

    /// The screen `target` actually shows: its HiDPI helper or mirror master while it is mirrored (a mirrored panel
    /// has no NSScreen and no frame of its own), else the display itself. Re-resolved on every use, so the cover
    /// follows HiDPI being turned on or off for the target.
    private static func coveredDisplay(for target: DisplayID) -> DisplayID {
        DisplayQuery.resolvedCaptureSource(for: target)
    }

    /// AppKit frame of the screen to cover.
    static func targetFrame(for target: DisplayID) -> NSRect {
        let covered = coveredDisplay(for: target)
        return NSScreen.screen(for: covered)?.frame ?? DisplayGeometry.appKitFrame(of: covered)
    }

    // MARK: StreamPresenter

    var availablePixelSize: CGSize {
        let scale = NSScreen.screen(for: Self.coveredDisplay(for: target))?.backingScaleFactor ?? window.backingScaleFactor
        return CGSize(width: window.frame.width * scale, height: window.frame.height * scale)
    }

    var isHidden: Bool {
        occlusionKnown && !window.occlusionState.contains(.visible)
    }

    func show() {
        window.setFrame(Self.targetFrame(for: target), display: true)
        window.orderFrontRegardless()
    }

    func apply(options: PIPOptions, sourceSize: CGSize) {
        let video = contentView.videoView
        video.rotation = options.rotation
        video.flipHorizontal = options.flipHorizontal
        video.flipVertical = options.flipVertical
        video.keepsAspectRatio = options.keepAspectRatio
        // Below full opacity the target's own content shows through the stream (and its letterbox bars).
        let opacity = CGFloat(options.opacity)
        window.alphaValue = opacity
        window.isOpaque = opacity >= 0.999
    }

    func setTitle(_ title: String) {
        window.title = title
    }

    func sourceDisplayDidChange(_ display: DisplayID) {}

    func displayConfigurationDidChange() {
        guard !isClosing else { return }
        let frame = Self.targetFrame(for: target)
        if window.frame != frame {
            window.setFrame(frame, display: true)
        }
        if !window.isVisible {
            window.orderFrontRegardless()
        }
        delegate?.presenterAvailableSizeDidChange(self)
    }

    func close() {
        guard !isClosing else { return }
        isClosing = true
        window.orderOut(nil)
        window.close()
        window.delegate = nil
        contentView.videoView.clear()
    }
}

extension FullScreenStreamController: NSWindowDelegate {
    func windowDidChangeOcclusionState(_ notification: Notification) {
        occlusionKnown = true
        delegate?.presenterVisibilityDidChange(self)
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        delegate?.presenterAvailableSizeDidChange(self)
    }

    func windowDidResize(_ notification: Notification) {
        delegate?.presenterAvailableSizeDidChange(self)
    }
}

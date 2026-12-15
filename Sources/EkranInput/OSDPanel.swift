import AppKit
import SwiftUI
import EkranCore

/// Borderless, non-activating, click-through HUD window that floats above full-screen apps on every Space
/// and is excluded from screenshots / screen recordings.
final class OSDPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(origin: .zero, size: OSDMetrics.levelSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: true)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        isExcludedFromWindowsMenu = true
        becomesKeyOnlyIfNeeded = true
        worksWhenModal = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
        animationBehavior = .none
        alphaValue = 0
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// One reusable HUD per display. Repeated presentations update the content in place and restart the
/// fade-out timer. Main thread only.
final class OSDPanelController {
    let hostID: DisplayID
    private let panel = OSDPanel()
    private let effectView = NSVisualEffectView()
    private let hostingView: NSHostingView<OSDRootView>
    private let model: OSDViewModel

    private var hideWork: DispatchWorkItem?
    /// Incremented on every present/hide so stale fade-out completions never hide a newer HUD.
    private var generation = 0
    private var maskRadius: CGFloat = -1
    private var lastPosition: OSDPosition = .bottomCenter
    private var lastScale: CGFloat = 1

    private static let fadeInDuration: TimeInterval = 0.14
    private static let fadeOutDuration: TimeInterval = 0.35
    private static let updateAnimation = Animation.easeOut(duration: 0.14)

    init(hostID: DisplayID) {
        self.hostID = hostID
        let model = OSDViewModel()
        self.model = model
        hostingView = NSHostingView(rootView: OSDRootView(model: model))

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.frame = NSRect(origin: .zero, size: OSDMetrics.levelSize)
        effectView.autoresizingMask = [.width, .height]

        // The panel's frame is managed manually; don't let SwiftUI impose window size constraints.
        hostingView.sizingOptions = []
        hostingView.frame = effectView.bounds
        hostingView.autoresizingMask = [.width, .height]
        effectView.addSubview(hostingView)

        panel.contentView = effectView
    }

    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0.01 }
    var isShowingLevel: Bool { model.content.isLevel }

    /// Shows `content` at `size` (points) inside `visibleFrame` (AppKit coordinates of the target screen).
    func present(_ content: OSDContent, size: CGSize, cornerRadius: CGFloat, scale: CGFloat,
                 in visibleFrame: NSRect, position: OSDPosition, duration: TimeInterval) {
        generation += 1
        let token = generation
        hideWork?.cancel()
        hideWork = nil

        let wasVisible = isVisible
        let sizeChanged = panel.frame.size != size
        lastPosition = position
        lastScale = scale

        if wasVisible && !sizeChanged {
            withAnimation(Self.updateAnimation) {
                apply(content, scale: scale, cornerRadius: cornerRadius)
            }
        } else {
            apply(content, scale: scale, cornerRadius: cornerRadius)
        }
        updateMask(cornerRadius: cornerRadius)

        let frame = Self.frame(for: size, in: visibleFrame, position: position, scale: scale)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        hostingView.layoutSubtreeIfNeeded()
        if sizeChanged { panel.invalidateShadow() }

        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = wasVisible ? 0.08 : Self.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        let work = DispatchWorkItem { [weak self] in self?.fadeOut(token: token) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, duration), execute: work)
    }

    /// Moves a visible HUD after the screen geometry changed.
    func reposition(in visibleFrame: NSRect) {
        guard isVisible else { return }
        let frame = Self.frame(for: panel.frame.size, in: visibleFrame, position: lastPosition, scale: lastScale)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// Hides immediately (no fade).
    func hide() {
        generation += 1
        hideWork?.cancel()
        hideWork = nil
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    func close() {
        hide()
        panel.close()
    }

    // MARK: - Private

    private func apply(_ content: OSDContent, scale: CGFloat, cornerRadius: CGFloat) {
        if model.scale != scale { model.scale = scale }
        if model.cornerRadius != cornerRadius { model.cornerRadius = cornerRadius }
        if model.content != content { model.content = content }
    }

    private func fadeOut(token: Int) {
        guard token == generation, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, token == self.generation else { return }
            self.panel.orderOut(nil)
        })
    }

    private func updateMask(cornerRadius: CGFloat) {
        guard abs(cornerRadius - maskRadius) > 0.01 else { return }
        maskRadius = cornerRadius
        effectView.maskImage = Self.maskImage(cornerRadius: cornerRadius)
    }

    /// Stretchable rounded-rect mask: rounds the blur and gives the window shadow the same shape.
    private static func maskImage(cornerRadius: CGFloat) -> NSImage {
        let edge = 2 * cornerRadius + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }

    /// Frame for a HUD of `size` in `visible` (a screen's visibleFrame) for the configured position.
    static func frame(for size: CGSize, in visible: NSRect, position: OSDPosition, scale: CGFloat) -> NSRect {
        let margin = max(12, 20 * scale)
        var x: CGFloat
        var y: CGFloat
        switch position {
        case .bottomCenter:
            x = visible.midX - size.width / 2
            y = visible.minY + max(visible.height * 0.12, margin)
        case .center:
            x = visible.midX - size.width / 2
            y = visible.midY - size.height / 2
        case .topCenter:
            x = visible.midX - size.width / 2
            y = visible.maxY - size.height - margin
        case .topRight:
            x = visible.maxX - size.width - margin
            y = visible.maxY - size.height - margin
        case .bottomRight:
            x = visible.maxX - size.width - margin
            y = visible.minY + margin
        }
        // Keep the HUD fully on its screen (tiny or rotated displays).
        x = min(max(x, visible.minX), max(visible.minX, visible.maxX - size.width))
        y = min(max(y, visible.minY), max(visible.minY, visible.maxY - size.height))
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }
}

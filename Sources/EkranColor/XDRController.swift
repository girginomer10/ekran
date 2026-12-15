import AppKit
import Metal
import MetalKit
import QuartzCore
import EkranCore

/// XDR / HDR brightness upscaling windows (BrightIntosh-style EDR technique).
///
/// When a layer with extended-dynamic-range content is on screen, macOS raises the backlight into the
/// display's EDR headroom and renders SDR content correspondingly darker so it looks unchanged.
/// - `.overlay`: a full-screen EDR layer filled with (f, f, f) and composited with "multiply" lifts every
///   pixel beneath it by f — SDR white ends up f times brighter.
/// - `.trigger`: a tiny EDR layer that only opens the headroom; the gamma table (scaled by f) does the boost.
@MainActor
final class XDRController {
    enum Mode: Equatable {
        case overlay
        case trigger
    }

    enum ShowResult {
        case shown
        /// No screen for the display right now (asleep / reconfiguring); the window appears with the screen.
        case pending
        case metalUnavailable
    }

    private final class Entry {
        let mode: Mode
        var factor: Double
        var window: NSWindow?
        var view: MTKView?
        var renderer: EDRRenderer?
        /// Trigger only: the window has been up long enough for the EDR headroom to open.
        var triggerReady = false
        var generation = 0

        init(mode: Mode, factor: Double) {
            self.mode = mode
            self.factor = factor
        }
    }

    private var entries: [DisplayID: Entry] = [:]
    private var keepAlive: Timer?

    /// Called when a trigger window has had time to open the EDR headroom (and once more a bit later).
    var onTriggerReady: (@MainActor (DisplayID) -> Void)?

    func mode(for id: DisplayID) -> Mode? { entries[id]?.mode }

    func isTriggerReady(_ id: DisplayID) -> Bool {
        guard let entry = entries[id], entry.mode == .trigger else { return false }
        return entry.triggerReady && entry.window != nil
    }

    var isEmpty: Bool { entries.isEmpty }

    /// Shows or updates the XDR window of a display. Updating the factor never recreates the window.
    @discardableResult
    func show(_ mode: Mode, factor: Double, for id: DisplayID) -> ShowResult {
        if let entry = entries[id], entry.mode == mode {
            entry.factor = factor
            if entry.window == nil { return build(entry, for: id) }
            entry.view?.clearColor = Self.clearColor(factor)
            draw(entry)
            return .shown
        }
        remove(id)
        let entry = Entry(mode: mode, factor: factor)
        entries[id] = entry
        let result = build(entry, for: id)
        if case .metalUnavailable = result {
            entries[id] = nil
        } else {
            Log.info(colorLog, "Display \(id): XDR boost \(mode == .overlay ? "EDR overlay" : "EDR trigger + gamma") on (×\(String(format: "%.2f", factor)))")
        }
        updateKeepAlive()
        return result
    }

    func remove(_ id: DisplayID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        tearDown(entry)
        updateKeepAlive()
        Log.info(colorLog, "Display \(id): XDR boost off")
    }

    func removeAll() {
        for entry in entries.values { tearDown(entry) }
        entries.removeAll()
        updateKeepAlive()
    }

    /// Re-fits windows after screen changes; windows of vanished screens are closed until the screen returns.
    func sync() {
        for (id, entry) in entries {
            guard let screen = ScreenLookup.screen(for: id) else {
                tearDown(entry)
                continue
            }
            if entry.window == nil {
                _ = build(entry, for: id)
            } else if let window = entry.window {
                let frame = Self.frame(for: entry.mode, on: screen)
                if window.frame != frame { window.setFrame(frame, display: false) }
                if !window.isVisible { window.orderFrontRegardless() }
                draw(entry)
            }
        }
    }

    /// Presents a fresh frame in every XDR view (keeps EDR engaged after wake / space changes).
    func redrawAll() {
        for entry in entries.values { draw(entry) }
    }

    // MARK: Building

    private func build(_ entry: Entry, for id: DisplayID) -> ShowResult {
        guard let screen = ScreenLookup.screen(for: id) else { return .pending }
        let screenDisplay = screen.displayID ?? id
        guard let device = CGDirectDisplayCopyCurrentMetalDevice(screenDisplay) ?? MTLCreateSystemDefaultDevice(),
              let renderer = EDRRenderer(device: device) else {
            Log.error(colorLog, "Display \(id): Metal is unavailable; XDR boost cannot be shown")
            return .metalUnavailable
        }
        let frame = Self.frame(for: entry.mode, on: screen)
        let window = Self.makeWindow(frame: frame)
        let view = Self.makeView(size: frame.size, device: device, factor: entry.factor, multiply: entry.mode == .overlay)
        view.delegate = renderer
        window.contentView = view
        window.setFrame(frame, display: false)
        window.orderFrontRegardless()

        entry.window = window
        entry.view = view
        entry.renderer = renderer
        entry.triggerReady = false
        entry.generation += 1
        draw(entry)
        if entry.mode == .trigger { scheduleTriggerReady(entry, for: id) }
        return .shown
    }

    private func scheduleTriggerReady(_ entry: Entry, for id: DisplayID) {
        let generation = entry.generation
        for delay in [0.3, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak entry] in
                MainActor.assumeIsolated {
                    guard let self, let entry, self.entries[id] === entry, entry.generation == generation, entry.window != nil else { return }
                    entry.triggerReady = true
                    self.onTriggerReady?(id)
                }
            }
        }
    }

    private func tearDown(_ entry: Entry) {
        entry.view?.delegate = nil
        entry.view?.isPaused = true
        if let window = entry.window {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        entry.window = nil
        entry.view = nil
        entry.renderer = nil
        entry.triggerReady = false
    }

    private func draw(_ entry: Entry) {
        guard let view = entry.view, let window = entry.window, window.isVisible else { return }
        view.draw()
    }

    /// A slow timer re-presents the EDR content so the headroom stays open (views draw on demand only).
    private func updateKeepAlive() {
        if entries.isEmpty {
            keepAlive?.invalidate()
            keepAlive = nil
            return
        }
        guard keepAlive == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.redrawAll() }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        keepAlive = timer
    }

    // MARK: Factories

    private static func frame(for mode: Mode, on screen: NSScreen) -> NSRect {
        switch mode {
        case .overlay:
            return screen.frame
        case .trigger:
            // ≈ 2×2 pixels in the top-left corner (masked by the rounded corners on MacBook Pro panels).
            let side = max(1, 2 / max(screen.backingScaleFactor, 1))
            return NSRect(x: screen.frame.minX, y: screen.frame.maxY - side, width: side, height: side)
        }
    }

    private static func makeWindow(frame: NSRect) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.sharingType = .none
        window.animationBehavior = .none
        window.canHide = false
        window.isExcludedFromWindowsMenu = true
        return window
    }

    private static func makeView(size: NSSize, device: MTLDevice, factor: Double, multiply: Bool) -> MTKView {
        let view = MTKView(frame: NSRect(origin: .zero, size: size), device: device)
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        view.colorPixelFormat = .rgba16Float
        view.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        view.clearColor = clearColor(factor)
        view.framebufferOnly = true
        // The content is a single uniform color: a tiny drawable stretched by Core Animation is enough and
        // avoids allocating full-screen 64-bit drawables (hundreds of MB on 5K/6K panels).
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 8, height: 8)
        // Draw on demand (explicit draw() calls + keep-alive timer) instead of a continuous render loop.
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        view.preferredFramesPerSecond = 5
        if let layer = view.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
            layer.isOpaque = false
            layer.pixelFormat = .rgba16Float
            layer.contentsGravity = .resize
            if multiply { layer.compositingFilter = "multiply" }
        }
        return view
    }

    private static func clearColor(_ factor: Double) -> MTLClearColor {
        let f = factor.isFinite ? max(1, factor) : 1
        return MTLClearColor(red: f, green: f, blue: f, alpha: 1)
    }
}

/// Renders a clear pass (the view's clear color is the whole content) and presents it.
@MainActor
final class EDRRenderer: NSObject, MTKViewDelegate {
    private let commandQueue: MTLCommandQueue

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue() else { return nil }
        commandQueue = queue
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let buffer = commandQueue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

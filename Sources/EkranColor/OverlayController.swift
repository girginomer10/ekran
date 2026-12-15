import AppKit
import EkranCore

/// Black overlay windows: translucent ones for software dimming and opaque ones for blackout.
///
/// Declarative: callers set the desired alpha / blackout per display and `sync()` creates, moves or
/// closes windows to match the current screens (a window whose screen vanished comes back with it).
@MainActor
final class OverlayController {
    /// Dimming overlays sit at the screen-saver level: above menus, the Dock and full-screen apps, below the cursor.
    static let dimLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    /// Blackout covers everything (shielding level, the highest level apps can use below the cursor).
    static let blackoutLevel = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))

    private var dimAlpha: [DisplayID: CGFloat] = [:]
    private var blackouts: Set<DisplayID> = []
    private var dimWindows: [DisplayID: NSWindow] = [:]
    private var blackoutWindows: [DisplayID: NSWindow] = [:]

    /// Sets the dimming overlay alpha of a display (nil or ~0 removes the overlay).
    func setDim(alpha: CGFloat?, for id: DisplayID) {
        if let alpha, alpha.isFinite, alpha > 0.0005 {
            if dimAlpha[id] == nil { Log.info(colorLog, "Display \(id): software dimming overlay on") }
            dimAlpha[id] = min(alpha, 1)
        } else if dimAlpha.removeValue(forKey: id) != nil {
            Log.info(colorLog, "Display \(id): software dimming overlay off")
        }
        syncDim(id)
    }

    func setBlackout(_ enabled: Bool, for id: DisplayID) {
        if enabled { blackouts.insert(id) } else { blackouts.remove(id) }
        syncBlackout(id)
    }

    func remove(_ id: DisplayID) {
        dimAlpha[id] = nil
        blackouts.remove(id)
        syncDim(id)
        syncBlackout(id)
    }

    func removeAll() {
        dimAlpha.removeAll()
        blackouts.removeAll()
        for window in dimWindows.values { Self.dispose(window) }
        for window in blackoutWindows.values { Self.dispose(window) }
        dimWindows.removeAll()
        blackoutWindows.removeAll()
    }

    /// Re-fits every window to its screen (after arrangement / resolution / connection changes).
    func sync() {
        for id in Set(dimAlpha.keys).union(dimWindows.keys) { syncDim(id) }
        for id in blackouts.union(blackoutWindows.keys) { syncBlackout(id) }
    }

    // MARK: Windows

    private func syncDim(_ id: DisplayID) {
        guard let alpha = dimAlpha[id], let screen = ScreenLookup.screen(for: id) else {
            if let window = dimWindows.removeValue(forKey: id) { Self.dispose(window) }
            return
        }
        let window = dimWindows[id] ?? Self.makeWindow(level: Self.dimLevel)
        dimWindows[id] = window
        if abs(window.alphaValue - alpha) > 0.0005 { window.alphaValue = alpha }
        Self.place(window, on: screen)
    }

    private func syncBlackout(_ id: DisplayID) {
        guard blackouts.contains(id), let screen = ScreenLookup.screen(for: id) else {
            if let window = blackoutWindows.removeValue(forKey: id) { Self.dispose(window) }
            return
        }
        let window = blackoutWindows[id] ?? Self.makeWindow(level: Self.blackoutLevel)
        blackoutWindows[id] = window
        window.alphaValue = 1
        Self.place(window, on: screen)
    }

    private static func place(_ window: NSWindow, on screen: NSScreen) {
        if window.frame != screen.frame { window.setFrame(screen.frame, display: false) }
        if !window.isVisible { window.orderFrontRegardless() }
    }

    private static func makeWindow(level: NSWindow.Level) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 64),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = level
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // Keep overlays out of screenshots, recordings and Ekran's own PIP/streams.
        window.sharingType = .none
        window.animationBehavior = .none
        window.canHide = false
        window.isExcludedFromWindowsMenu = true
        window.alphaValue = 0
        return window
    }

    private static func dispose(_ window: NSWindow) {
        window.orderOut(nil)
        window.close()
    }
}

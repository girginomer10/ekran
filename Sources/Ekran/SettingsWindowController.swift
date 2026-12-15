import AppKit
import SwiftUI
import EkranCore
import EkranSettingsUI

/// Hosts the SwiftUI settings UI in a regular window (works for an LSUIElement app).
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    convenience init() {
        let host = NSHostingController(rootView: SettingsRootView()
            .environmentObject(AppState.shared)
            .environmentObject(SettingsStore.shared))
        let window = NSWindow(contentViewController: host)
        window.title = "Ekran Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = false
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 900, height: 620))
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("EkranSettingsWindow")
        self.init(window: window)
        window.delegate = self
    }

    func show() {
        guard let window else { return }
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

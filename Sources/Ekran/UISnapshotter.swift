import AppKit
import SwiftUI
import EkranCore
import EkranMenuUI
import EkranSettingsUI

/// Developer tool: renders the menu popover and every settings tab to PNG files, then quits.
///
/// Enabled only when the `EKRAN_SNAPSHOT_DIR` environment variable names an output folder, e.g.
///   EKRAN_SNAPSHOT_DIR=/tmp/ekran-shots build/Ekran.app/Contents/MacOS/Ekran
/// Rendering happens inside Ekran's own process (no Screen Recording permission needed), with live services,
/// in light and dark appearance. Used for README screenshots and visual checks.
enum UISnapshotter {
    static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["EKRAN_SNAPSHOT_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static func runIfRequested() {
        guard let directory = outputDirectory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Log.info("app", "Snapshot mode: writing UI renders to \(directory.path)")
        // Give DDC probing and display enumeration time to fill AppState.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            Session(directory: directory).run()
        }
    }

    private final class Session {
        let directory: URL
        var steps: [() -> Void] = []
        var window: NSWindow?

        init(directory: URL) { self.directory = directory }

        func run() {
            let originalTab = AppState.shared.settingsTab
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let suffix = appearance == .aqua ? "light" : "dark"
                steps.append { [self] in
                    host(MenuContentView(), width: 380, height: nil, appearance: appearance)
                }
                steps.append { [self] in capture(name: "menu-\(suffix)") }
                for tab in SettingsTab.allCases {
                    steps.append { [self] in
                        AppState.shared.settingsTab = tab
                        host(SettingsRootView(), width: 900, height: 620, appearance: appearance)
                    }
                    steps.append { [self] in capture(name: "settings-\(tab.rawValue)-\(suffix)") }
                }
            }
            steps.append {
                AppState.shared.settingsTab = originalTab
                Log.info("app", "Snapshot mode finished")
                NSApp.terminate(nil)
            }
            next()
        }

        private func next() {
            guard !steps.isEmpty else { return }
            let step = steps.removeFirst()
            step()
            // Let SwiftUI lay out and finish async work (onAppear loads, images) between steps.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in next() }
        }

        private func host<V: View>(_ view: V, width: CGFloat, height: CGFloat?, appearance: NSAppearance.Name) {
            window?.orderOut(nil)
            let root = AnyView(view
                .environmentObject(AppState.shared)
                .environmentObject(SettingsStore.shared))
            let window: NSWindow
            if let height {
                // Same window setup as SettingsWindowController, so split-view columns size like the real window.
                window = NSWindow(contentViewController: NSHostingController(rootView: root))
                window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                window.toolbarStyle = .unified
                window.setContentSize(NSSize(width: width, height: height))
            } else {
                // Popover content: size to fit like NSPopover's preferredContentSize.
                let hosting = NSHostingView(rootView: root)
                hosting.frame = NSRect(x: 0, y: 0, width: width, height: 600)
                hosting.layoutSubtreeIfNeeded()
                let fitted = NSSize(width: width, height: max(200, min(hosting.fittingSize.height, 1400)))
                window = NSWindow(contentRect: NSRect(origin: .zero, size: fitted), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
                window.contentView = hosting
            }
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            self.window = window
        }

        private func capture(name: String) {
            guard let view = window?.contentView else { return }
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            view.cacheDisplay(in: bounds, to: rep)
            // cacheDisplay does not include the window background: composite onto an opaque one.
            guard let output = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: output) else { return }
            output.size = rep.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            (window?.appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: rep.size).fill()
            }
            rep.draw(in: NSRect(origin: .zero, size: rep.size), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            guard let data = output.representation(using: .png, properties: [:]) else { return }
            let url = directory.appendingPathComponent("\(name).png")
            do {
                try data.write(to: url)
            } catch {
                Log.error("app", "Snapshot \(name) failed: \(error.localizedDescription)")
            }
        }
    }
}

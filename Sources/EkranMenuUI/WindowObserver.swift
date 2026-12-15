import SwiftUI
import AppKit

/// Invisible AppKit view that reports the hosting window's lifecycle:
/// - `onScreen` whenever the window is attached, becomes key or moves to another screen (used to cap the
///   popover height to the screen it is shown on);
/// - `onShow` once per presentation (debounced), used to refresh data each time the popover opens.
struct WindowObserver: NSViewRepresentable {
    var onScreen: (NSScreen?) -> Void
    var onShow: () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onScreen = onScreen
        view.onShow = onShow
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onScreen = onScreen
        view.onShow = onShow
    }

    final class ObserverView: NSView {
        var onScreen: ((NSScreen?) -> Void)?
        var onShow: (() -> Void)?
        private var lastShow = Date.distantPast
        /// Popover presentations closer together than this count as one.
        private static let showDebounce: TimeInterval = 0.5

        override var intrinsicContentSize: NSSize { .zero }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                               name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidChangeScreen(_:)),
                               name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidChangeOcclusion(_:)),
                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
            report(show: true)
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) { report(show: true) }
        @objc private func windowDidChangeScreen(_ notification: Notification) { report(show: false) }
        @objc private func windowDidChangeOcclusion(_ notification: Notification) {
            report(show: window?.occlusionState.contains(.visible) == true)
        }

        /// Dispatched asynchronously so SwiftUI state is never mutated during a view update, and so the
        /// popover window has been positioned on its final screen.
        private func report(show: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                self.onScreen?(window.screen)
                guard show else { return }
                let now = Date()
                if now.timeIntervalSince(self.lastShow) >= Self.showDebounce {
                    self.lastShow = now
                    self.onShow?()
                }
            }
        }
    }
}

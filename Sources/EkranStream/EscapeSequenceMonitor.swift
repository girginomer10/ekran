import AppKit
import ApplicationServices

/// Safety net for full-screen streams (which cover a whole display and ignore the mouse): pressing
/// Escape three times within a short interval triggers `onTrigger`.
///
/// The local monitor works whenever Ekran is active. The global monitor only receives key events when
/// Ekran is trusted for Accessibility; it is installed only in that case so it can never cause a prompt.
final class EscapeSequenceMonitor {
    var onTrigger: (() -> Void)?
    private(set) var isEnabled = false

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var pressTimes: [TimeInterval] = []

    private static let escapeKeyCode: UInt16 = 53
    private static let requiredPresses = 3
    private static let interval: TimeInterval = 1.2

    /// True when the global (background) part can work.
    static var worksInBackground: Bool { AXIsProcessTrusted() }

    /// Main thread.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else {
            // Pick up an Accessibility grant that happened while enabled.
            if enabled, globalMonitor == nil, Self.worksInBackground { installGlobalMonitor() }
            return
        }
        isEnabled = enabled
        if enabled {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event)
                return event
            }
            if Self.worksInBackground { installGlobalMonitor() }
        } else {
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            localMonitor = nil
            globalMonitor = nil
            pressTimes.removeAll()
        }
    }

    private func installGlobalMonitor() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
        }
    }

    private func handle(_ event: NSEvent) {
        guard event.keyCode == Self.escapeKeyCode, !event.isARepeat else { return }
        let now = event.timestamp
        pressTimes = pressTimes.filter { now - $0 < Self.interval } + [now]
        if pressTimes.count >= Self.requiredPresses {
            pressTimes.removeAll()
            onTrigger?()
        }
    }
}

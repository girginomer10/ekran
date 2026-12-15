import Foundation
import EkranCore

/// Drives smooth brightness transitions with one 60 Hz main-thread timer shared by all displays.
/// The timer only exists while at least one transition is running.
final class BrightnessAnimator {
    private struct Track {
        var from: Double
        var to: Double
        var start: TimeInterval
        var duration: TimeInterval
    }

    private var tracks: [DisplayID: Track] = [:]
    private var timer: Timer?

    /// Called on the main thread for every frame: (display, value, finished).
    var onFrame: ((DisplayID, Double, Bool) -> Void)?

    var animatingIDs: [DisplayID] { Array(tracks.keys) }

    func isAnimating(_ id: DisplayID) -> Bool { tracks[id] != nil }

    /// Starts or retargets a transition. Retargeting starts from the caller's current value, so key repeats
    /// keep moving smoothly instead of restarting from an old position.
    func animate(_ id: DisplayID, from: Double, to: Double, duration: TimeInterval) {
        tracks[id] = Track(from: from, to: to, start: ProcessInfo.processInfo.systemUptime, duration: max(0.016, duration))
        startTimerIfNeeded()
    }

    func cancel(_ id: DisplayID) {
        guard tracks.removeValue(forKey: id) != nil else { return }
        stopTimerIfIdle()
    }

    func cancelAll() {
        tracks.removeAll()
        stopTimerIfIdle()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.002
        // .common keeps frames coming while a menu or slider is tracking the mouse.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimerIfIdle() {
        guard tracks.isEmpty else { return }
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        for id in Array(tracks.keys) {
            // A previous frame callback may have cancelled this track.
            guard let track = tracks[id] else { continue }
            let t = ((now - track.start) / track.duration).clamped(to: 0...1)
            let finished = t >= 1
            if finished { tracks[id] = nil }
            // Ease-out cubic: responds immediately, lands gently.
            let eased = 1 - pow(1 - t, 3)
            let value = finished ? track.to : track.from + (track.to - track.from) * eased
            onFrame?(id, value, finished)
        }
        stopTimerIfIdle()
    }
}

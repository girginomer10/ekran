import Foundation
import EkranCore
import EkranPrivate

/// DisplayServices I/O on a serial background queue, so the main thread never waits on the backlight driver
/// (Apple external displays answer over USB). Rapid writes are coalesced per display: only the latest value is
/// applied. Reads share the queue, so they always observe earlier writes.
///
/// The queue itself runs at utility QoS, which is what periodic poll reads get. Everything someone waits for (writes,
/// capability queries, requested reads) is submitted at user-initiated QoS with `.enforceQoS` (without the flag the
/// queue's QoS would win); the system also raises the priority of a poll queued ahead of it, so it is not held up by
/// low-priority work. The order stays FIFO.
final class NativeBrightnessIO {
    private let queue = DispatchQueue(label: "app.ekran.brightness.native", qos: .utility)
    private let lock = NSLock()
    private var pendingWrites: [DisplayID: Double] = [:]
    /// Accessed on `queue` only.
    private var notifyItems: [DisplayID: DispatchWorkItem] = [:]
    /// Displays whose last write DisplayServices rejected. Accessed on `queue` only.
    private var rejected: Set<DisplayID> = []

    /// DisplayServicesBrightnessChanged (announces a change to other UIs) is no longer exported on recent macOS
    /// (27 and later). Resolved once; when it is missing the announcement is skipped and that is logged once.
    private static let changeNotificationAvailable: Bool = {
        let available = EKDisplayServicesBrightnessChangedAvailable()
        if !available {
            Log.info(BrightnessService.category,
                     "DisplayServicesBrightnessChanged is not available on this macOS; native brightness changes are not announced separately")
        }
        return available
    }()

    /// Whether DisplayServices can drive the display and, if so, its current level. Completion on the main thread.
    func query(_ id: DisplayID, completion: @escaping (_ canChange: Bool, _ value: Double?) -> Void) {
        queue.async(qos: .userInitiated, flags: .enforceQoS) {
            let canChange = EKDisplayServicesCanChangeBrightness(id)
            var raw: Float = 0
            let value: Double? = canChange && EKDisplayServicesGetBrightness(id, &raw) ? Double(raw) : nil
            DispatchQueue.main.async { completion(canChange, value) }
        }
    }

    /// Current level, nil if it could not be read. Completion on the main thread. `periodic` reads (polling) run at
    /// the queue's utility QoS, others at user-initiated QoS.
    func read(_ id: DisplayID, periodic: Bool = false, completion: @escaping (Double?) -> Void) {
        let work = {
            var raw: Float = 0
            let value: Double? = EKDisplayServicesGetBrightness(id, &raw) ? Double(raw) : nil
            DispatchQueue.main.async { completion(value) }
        }
        if periodic {
            queue.async(execute: work)
        } else {
            queue.async(qos: .userInitiated, flags: .enforceQoS, execute: work)
        }
    }

    /// Queues a write. `onResult(id, accepted)` runs on the main thread when DisplayServices rejects the value, and
    /// once with `accepted == true` for the first write it takes again after a rejection.
    func write(_ id: DisplayID, value: Double, onResult: @escaping (DisplayID, Bool) -> Void) {
        lock.lock()
        let alreadyQueued = pendingWrites[id] != nil
        pendingWrites[id] = value.clamped(to: 0...1)
        lock.unlock()
        guard !alreadyQueued else { return }
        queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in self?.performWrite(id, onResult: onResult) }
    }

    func hasPendingWrite(_ id: DisplayID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingWrites[id] != nil
    }

    /// Blocks until queued I/O has run (used at quit).
    func waitUntilIdle() {
        queue.sync {}
    }

    private func performWrite(_ id: DisplayID, onResult: @escaping (DisplayID, Bool) -> Void) {
        lock.lock()
        let value = pendingWrites.removeValue(forKey: id)
        lock.unlock()
        guard let value else { return }
        if EKDisplayServicesSetBrightness(id, Float(value)) {
            if Self.changeNotificationAvailable { scheduleChangeNotification(id, value: value) }
            if rejected.remove(id) != nil { DispatchQueue.main.async { onResult(id, true) } }
        } else {
            rejected.insert(id)
            DispatchQueue.main.async { onResult(id, false) }
        }
    }

    /// Propagates the final level to the system once writes settle (keeps Control Center and other UIs in sync)
    /// instead of after every animation frame.
    private func scheduleChangeNotification(_ id: DisplayID, value: Double) {
        notifyItems[id]?.cancel()
        let item = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) { EKDisplayServicesBrightnessChanged(id, value) }
        notifyItems[id] = item
        queue.asyncAfter(deadline: .now() + 0.15, execute: item)
    }
}

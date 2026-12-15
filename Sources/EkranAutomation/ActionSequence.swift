import Foundation
import EkranCore

/// Runs a list of steps one after another on the MAIN queue. Waiting between steps is done with
/// `asyncAfter`, so the main thread is never blocked (display reconfigurations need time to settle).
///
/// Each step decides how long to wait before the next one (e.g. 1.5 s after a topology change, 0 when
/// nothing changed). Asynchronous steps receive a continuation they must call exactly once.
/// The sequence keeps itself alive while it runs (pending dispatch blocks retain it).
final class ActionSequence {
    /// Call with the delay to wait before the next step.
    typealias Continuation = (_ delayBeforeNext: TimeInterval) -> Void
    typealias AsyncWork = (_ next: @escaping Continuation) -> Void

    private struct Step {
        let label: String
        let work: AsyncWork
    }

    let id = UUID()
    let name: String
    private var steps: [Step] = []
    private var pendingStep: DispatchWorkItem?
    private var completion: ((_ cancelled: Bool) -> Void)?
    private(set) var isCancelled = false
    private(set) var isFinished = false
    private(set) var isStarted = false

    init(name: String) {
        self.name = name
    }

    /// Adds a synchronous step; its return value is the delay before the next step.
    @discardableResult
    func then(_ label: String, _ work: @escaping () -> TimeInterval) -> ActionSequence {
        steps.append(Step(label: label) { next in next(work()) })
        return self
    }

    /// Adds an asynchronous step; call `next(delay)` exactly once when done.
    @discardableResult
    func thenAsync(_ label: String, _ work: @escaping AsyncWork) -> ActionSequence {
        steps.append(Step(label: label, work: work))
        return self
    }

    /// Waits a fixed time.
    @discardableResult
    func wait(_ seconds: TimeInterval) -> ActionSequence {
        then("wait \(seconds)s") { max(0, seconds) }
    }

    /// Polls `condition` every `interval` seconds until it is true or `timeout` elapses (never blocks).
    @discardableResult
    func waitUntil(_ label: String, timeout: TimeInterval, interval: TimeInterval = 0.25,
                   _ condition: @escaping () -> Bool) -> ActionSequence {
        thenAsync(label) { [unowned self] next in
            let deadline = Date().addingTimeInterval(timeout)
            func poll() {
                if self.isCancelled || condition() || Date() >= deadline {
                    next(0)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) { poll() }
            }
            poll()
        }
    }

    /// Starts the sequence (on the main queue). `completion` is called exactly once, on the main queue.
    func start(completion: ((_ cancelled: Bool) -> Void)? = nil) {
        guard !isStarted else { return }
        isStarted = true
        self.completion = completion
        MainThread.run { self.runStep(at: 0) }
    }

    /// Stops before the next step. A running step finishes; an inter-step delay is cancelled and `completion`
    /// runs on the next main-queue turn with `cancelled = true` (never synchronously, so callers that cancel
    /// one sequence before starting the next keep suppression nesting intact).
    func cancel() {
        MainThread.run {
            guard !self.isFinished else { return }
            self.isCancelled = true
            if !self.isStarted {
                self.finish()
            } else if let pending = self.pendingStep {
                pending.cancel()
                self.pendingStep = nil
                DispatchQueue.main.async { self.finish() }
            }
        }
    }

    private func runStep(at index: Int) {
        guard !isFinished else { return }
        if isCancelled || index >= steps.count {
            finish()
            return
        }
        let step = steps[index]
        var continued = false
        Log.debug("automation", "\(name): \(step.label)")
        step.work { [self] delay in
            MainThread.run {
                guard !continued, !self.isFinished else { return }
                continued = true
                if self.isCancelled {
                    DispatchQueue.main.async { self.finish() }
                    return
                }
                let item = DispatchWorkItem { [self] in
                    self.pendingStep = nil
                    self.runStep(at: index + 1)
                }
                self.pendingStep = item
                if delay > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                } else {
                    DispatchQueue.main.async(execute: item)
                }
            }
        }
    }

    private func finish() {
        guard !isFinished else { return }
        pendingStep?.cancel()
        pendingStep = nil
        isFinished = true
        let completion = self.completion
        self.completion = nil
        steps.removeAll()
        completion?(isCancelled)
    }
}

/// Tracks running sequences so they can be cancelled together (e.g. at quit).
final class SequenceRegistry {
    private var running: [UUID: ActionSequence] = [:]

    var isEmpty: Bool { running.isEmpty }

    /// Starts `sequence` and keeps a reference until it finishes.
    func run(_ sequence: ActionSequence, completion: ((_ cancelled: Bool) -> Void)? = nil) {
        MainThread.run { [weak self] in
            self?.running[sequence.id] = sequence
            sequence.start { [weak self] cancelled in
                self?.running[sequence.id] = nil
                completion?(cancelled)
            }
        }
    }

    func cancelAll() {
        MainThread.run {
            let all = Array(self.running.values)
            self.running.removeAll()
            all.forEach { $0.cancel() }
        }
    }
}

/// A cancellable one-shot timer on the main queue (re-scheduling replaces the pending work).
final class MainTimer {
    private var item: DispatchWorkItem?
    private var block: (() -> Void)?
    private(set) var fireDate: Date?

    var isScheduled: Bool { item != nil }

    func schedule(after seconds: TimeInterval, _ block: @escaping () -> Void) {
        let delay = max(0, seconds)
        item?.cancel()
        self.block = block
        fireDate = Date().addingTimeInterval(delay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.item = nil
            self.fireDate = nil
            let action = self.block
            self.block = nil
            action?()
        }
        item = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// If scheduled to fire earlier than `date`, moves the scheduled work to `date`.
    func postpone(until date: Date) {
        guard let fireDate, fireDate < date, let action = block else { return }
        schedule(after: max(0, date.timeIntervalSinceNow), action)
    }

    func cancel() {
        item?.cancel()
        item = nil
        block = nil
        fireDate = nil
    }
}

/// Sliding-window rate limiter ("at most N events per window").
struct RateLimiter<Key: Hashable> {
    let limit: Int
    let window: TimeInterval
    private var events: [Key: [Date]] = [:]

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    /// True if another event for `key` is allowed right now (does not record it).
    mutating func allows(_ key: Key, now: Date = Date()) -> Bool {
        prune(key, now: now)
        return (events[key]?.count ?? 0) < limit
    }

    mutating func record(_ key: Key, now: Date = Date()) {
        prune(key, now: now)
        events[key, default: []].append(now)
    }

    mutating func reset() { events.removeAll() }

    private mutating func prune(_ key: Key, now: Date) {
        guard var list = events[key] else { return }
        list.removeAll { now.timeIntervalSince($0) > window }
        events[key] = list.isEmpty ? nil : list
    }
}

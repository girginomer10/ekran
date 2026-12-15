import Foundation
import CoreGraphics
import EkranCore

/// An active (filtering) CGEvent tap at session level, inserted at the head of the event stream, hosted on a
/// dedicated high-priority thread with its own CFRunLoop.
///
/// Why a thread of its own: an active keyboard tap holds every keystroke of every app until its callback returns.
/// On the main run loop, any main-thread stall (a display reconfiguration, a SwiftUI layout, a modal prompt) would
/// stall typing system-wide and eventually make WindowServer disable the tap. Here the callback only ever waits for
/// its own thread, which does nothing else.
///
/// Threading:
///  • `install`, `uninstall`, `reenableIfNeeded` and `shutdown` are called on the MAIN thread. The tap itself is
///    created, enabled, re-enabled and destroyed on the tap thread (blocks performed on its run loop, so they run
///    strictly in the order they were requested — an uninstall always completes before a later install).
///  • The handler runs on the TAP THREAD. It must not touch main-thread state (AppState, SettingsStore, NSScreen,
///    NSWorkspace, Services) and must return quickly: every keystroke passes through it.
///
/// The tap only ever exists while Accessibility access is granted; `KeyboardService` owns the policy.
final class EventTap {
    /// Return `true` to swallow the event, `false` to let it continue to the system/apps. Called on the tap thread.
    typealias Handler = (_ type: CGEventType, _ event: CGEvent) -> Bool

    enum InstallResult {
        case installed
        /// The system refused to create the tap (typically missing or stale Accessibility access).
        case refused
        /// The tap thread did not answer in time (system under heavy load); nothing was installed — retry later.
        case timedOut
    }

    /// Longest the main thread waits for the tap thread to start or to report an install result.
    private static let handshakeTimeout: TimeInterval = 0.5

    /// A running tap thread: its run loop and the host confined to it.
    private struct TapThread {
        let host: TapHost
        let runLoop: CFRunLoop
    }

    private let mask: CGEventMask
    private let threadName: String
    /// Main thread only.
    private var thread: TapThread?
    private var installed = false

    init(mask: CGEventMask, threadName: String) {
        self.mask = mask
        self.threadName = threadName
    }

    deinit {
        shutdown()
    }

    /// Whether a tap is installed (as far as the main thread knows). Main thread only.
    var isInstalled: Bool { installed }

    /// Creates the tap on the tap thread (starting the thread if needed) and waits briefly for the result.
    /// `handler` belongs to this tap only: it is released when the tap is uninstalled. Main thread only.
    func install(handler: @escaping Handler) -> InstallResult {
        if installed { return .installed }
        guard let thread = startThreadIfNeeded() else { return .timedOut }
        let host = thread.host
        let reply = Handshake<Bool>()
        Self.perform(on: thread.runLoop) {
            guard !reply.isAbandoned else { return }
            let created = host.createTap(handler: handler)
            // The caller gave up waiting in the meantime: undo, it tries again later.
            if !reply.deliver(created), created { host.destroyTap() }
        }
        guard let created = reply.wait(timeout: Self.handshakeTimeout) else { return .timedOut }
        installed = created
        return created ? .installed : .refused
    }

    /// Disables and destroys the tap (asynchronously, on the tap thread). Safe to call when not installed.
    /// Main thread only.
    func uninstall() {
        guard installed else { return }
        installed = false
        guard let thread else { return }
        let host = thread.host
        Self.perform(on: thread.runLoop) { host.destroyTap() }
    }

    /// Health check: re-enables the tap if the system disabled it without telling us. Main thread only.
    func reenableIfNeeded() {
        guard installed, let thread else { return }
        let host = thread.host
        Self.perform(on: thread.runLoop) { host.reenableIfDisabled() }
    }

    /// Uninstalls the tap and ends the tap thread (the next `install` starts a new one). Main thread only.
    func shutdown() {
        uninstall()
        guard let thread else { return }
        self.thread = nil
        Self.perform(on: thread.runLoop) { CFRunLoopStop(CFRunLoopGetCurrent()) }
    }

    // MARK: - Tap thread

    private func startThreadIfNeeded() -> TapThread? {
        if let thread { return thread }
        let host = TapHost(mask: mask)
        let started = Handshake<CFRunLoop>()
        let worker = Thread {
            let runLoop: CFRunLoop = CFRunLoopGetCurrent()
            // A source that is never signalled keeps CFRunLoopRun alive while no tap is installed.
            var context = CFRunLoopSourceContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil,
                                                 equal: nil, hash: nil, schedule: nil, cancel: nil, perform: { _ in })
            guard let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) else { return }
            CFRunLoopAddSource(runLoop, keepAlive, .defaultMode)
            // Nobody is waiting any more (the main thread timed out): do not linger.
            guard started.deliver(runLoop) else { return }
            CFRunLoopRun()
            host.destroyTap()
            CFRunLoopRemoveSource(runLoop, keepAlive, .defaultMode)
        }
        worker.name = threadName
        worker.qualityOfService = .userInteractive
        worker.start()
        guard let runLoop = started.wait(timeout: Self.handshakeTimeout) else {
            Log.warning("input", "The media key tap thread did not start in time")
            return nil
        }
        let thread = TapThread(host: host, runLoop: runLoop)
        self.thread = thread
        return thread
    }

    private static func perform(on runLoop: CFRunLoop, _ block: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }
}

/// The tap thread's side: one per tap thread, every member confined to that thread.
private final class TapHost {
    private let mask: CGEventMask
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var handler: EventTap.Handler?
    /// How often the system disabled the tap because the callback was too slow (diagnostics).
    private var timeoutCount = 0

    init(mask: CGEventMask) {
        self.mask = mask
    }

    /// Creates the tap and attaches it to the current (tap thread's) run loop.
    func createTap(handler: @escaping EventTap.Handler) -> Bool {
        destroyTap()
        // Unretained: the thread keeps the host alive, and the port is invalidated on it before the thread ends.
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let newPort = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                              place: .headInsertEventTap,
                                              options: .defaultTap,
                                              eventsOfInterest: mask,
                                              callback: ekranEventTapCallback,
                                              userInfo: info)
        else { return false }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newPort, 0) else {
            CFMachPortInvalidate(newPort)
            return false
        }
        self.handler = handler
        port = newPort
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetCurrent(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newPort, enable: true)
        return true
    }

    /// Disables and destroys the tap and releases its handler. Safe to call when there is none.
    func destroyTap() {
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
            CFMachPortInvalidate(port)
        }
        port = nil
        source = nil
        handler = nil
    }

    func reenableIfDisabled() {
        guard let port, !CGEvent.tapIsEnabled(tap: port) else { return }
        CGEvent.tapEnable(tap: port, enable: true)
        Log.info("input", "Media key tap was found disabled; re-enabled")
    }

    fileprivate func process(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system turns the tap off when the callback is too slow or on certain user input.
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            if type == .tapDisabledByTimeout {
                timeoutCount += 1
                Log.warning("input", "Media key tap was disabled by a timeout (\(timeoutCount)x); re-enabled")
            } else {
                Log.debug("input", "Media key tap was disabled by user input; re-enabled")
            }
            return Unmanaged.passUnretained(event)
        default:
            guard let handler else { return Unmanaged.passUnretained(event) }
            return handler(type, event) ? nil : Unmanaged.passUnretained(event)
        }
    }
}

/// C callback for the tap (runs on the tap thread); `userInfo` is an unretained `TapHost`.
private func ekranEventTapCallback(proxy: CGEventTapProxy,
                                   type: CGEventType,
                                   event: CGEvent,
                                   userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<TapHost>.fromOpaque(userInfo).takeUnretainedValue().process(type: type, event: event)
}

/// One-shot hand-off of a value from the tap thread to a main-thread caller that waits a bounded time.
private final class Handshake<Value> {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Value?
    private var abandoned = false

    /// True once the caller stopped waiting (checked by the tap thread before doing the work).
    var isAbandoned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return abandoned
    }

    /// Tap-thread side. Returns false when the caller already gave up — the tap thread must then undo its work.
    func deliver(_ newValue: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !abandoned else { return false }
        value = newValue
        semaphore.signal()
        return true
    }

    /// Caller side. nil when nothing arrived within `timeout`; the hand-off is then abandoned.
    func wait(timeout: TimeInterval) -> Value? {
        _ = semaphore.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        if let value { return value }
        abandoned = true
        return nil
    }
}

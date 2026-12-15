import Foundation
import AppKit
import CoreGraphics
import ColorSync
import Security

// MARK: - Login session

public enum LoginSession {
    /// Identifies the current login session: the kernel boot session UUID (falling back to boot time in whole minutes
    /// only if the sysctl fails) plus the audit session ID. It changes at every logout/login and every reboot
    /// (audit session IDs restart at boot, so the ID alone can repeat), stays immune to wall-clock/NTP adjustments,
    /// and stays the same while Ekran is relaunched within one session. Cached once per process.
    public static let current: String = {
        let bootID = bootSessionUUID() ?? bootTimeFallback()
        var sessionID = SecuritySessionId()
        var attributes = SessionAttributeBits()
        // callerSecuritySession is ((SecuritySessionId)-1), which Swift does not import.
        let status = SessionGetInfo(SecuritySessionId.max, &sessionID, &attributes)
        return "\(bootID)-\(status == errSecSuccess ? sessionID : 0)"
    }()

    private static func bootSessionUUID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size + 1)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let uuid = String(cString: buffer)
        return uuid.isEmpty ? nil : uuid
    }

    private static func bootTimeFallback() -> String {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        let bootMinutes = sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 ? Int(boot.tv_sec) / 60 : 0
        return "\(bootMinutes)"
    }
}

// MARK: - Display identity

extension DisplayKey {
    /// Stable key for an online display: ColorSync UUID (stable across reboots for the same panel/EDID),
    /// falling back to vendor/product/serial.
    public static func make(for id: DisplayID) -> DisplayKey {
        if let unmanaged = CGDisplayCreateUUIDFromDisplayID(id) {
            let uuid = unmanaged.takeRetainedValue()
            if let s = CFUUIDCreateString(nil, uuid) as String?, !s.isEmpty {
                return DisplayKey(s)
            }
        }
        return DisplayKey("v\(CGDisplayVendorNumber(id))-p\(CGDisplayModelNumber(id))-s\(CGDisplaySerialNumber(id))")
    }
}

// MARK: - NSScreen helpers

extension NSScreen {
    /// CGDirectDisplayID of this screen.
    public var displayID: DisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { DisplayID($0.uint32Value) }
    }

    public static func screen(for id: DisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == id }
    }

    /// The screen containing the mouse cursor.
    public static var underMouse: NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }
}

public enum DisplayGeometry {
    /// Display under the mouse cursor (CoreGraphics), or the main display.
    public static func displayUnderMouse() -> DisplayID {
        if let id = NSScreen.underMouse?.displayID { return id }
        return CGMainDisplayID()
    }

    /// Converts a CoreGraphics global rect (top-left origin) to AppKit screen coordinates (bottom-left origin).
    public static func appKitRect(fromCG rect: CGRect) -> NSRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: rect.origin.x, y: mainHeight - rect.origin.y - rect.height, width: rect.width, height: rect.height)
    }

    /// AppKit frame of a display (works for displays without an NSScreen yet).
    public static func appKitFrame(of id: DisplayID) -> NSRect {
        if let s = NSScreen.screen(for: id) { return s.frame }
        return appKitRect(fromCG: CGDisplayBounds(id))
    }

    /// Display containing the center of the frontmost application's front window (nil if unknown).
    public static func displayWithKeyWindow() -> DisplayID? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width > 40, bounds.height > 40
            else { continue }
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            var ids = [CGDirectDisplayID](repeating: 0, count: 8)
            var count: UInt32 = 0
            if CGGetDisplaysWithPoint(center, 8, &ids, &count) == .success, count > 0 { return ids[0] }
        }
        return nil
    }
}

// MARK: - Threading

public enum MainThread {
    /// Runs immediately when already on the main thread, otherwise asynchronously on it.
    public static func run(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Runs synchronously on the main thread (safe from the main thread itself).
    public static func sync<T>(_ block: () -> T) -> T {
        if Thread.isMainThread { return block() }
        return DispatchQueue.main.sync(execute: block)
    }
}

/// Runs work on the main thread from the RUN LOOP instead of from a GCD main-queue drain.
///
/// The main dispatch queue is serial: while one of its blocks runs, a modal session (NSAlert.runModal, runModal(for:))
/// or nested run loop started inside it serves events, run-loop sources and timers, but NO other main-queue block,
/// `asyncAfter` or `DispatchSource(queue: .main)` until it returns. Frames, hotkeys, display refreshes, AppState
/// hops and countdowns all stall. Anything that may show a modal alert, run a nested run loop or wait for main-queue
/// completions must therefore start from here (or from a Timer / perform(_:with:afterDelay:)), never from
/// `DispatchQueue.main.async`. Timers that are safety nets (auto-revert countdowns) belong in `.common` modes, which
/// keep firing during menus, drags and every modal session.
public enum MainRunLoop {
    /// Schedules `block` on the main run loop in `modes` and wakes it. Callable from any thread; `block` always runs
    /// later on the main thread, never inline. `.default` (the default) does not run inside menu tracking or another
    /// modal session; `.common` does.
    public static func perform(inModes modes: [RunLoop.Mode] = [.default], _ block: @escaping () -> Void) {
        RunLoop.main.perform(inModes: modes, block: block)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// A one-shot Timer on the main run loop in `modes` that runs `block` after `delay` seconds. Main thread only;
    /// invalidate the returned timer to cancel it.
    @discardableResult
    public static func schedule(after delay: TimeInterval, inModes modes: [RunLoop.Mode] = [.default],
                                _ block: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { _ in block() }
        for mode in modes { RunLoop.main.add(timer, forMode: mode) }
        return timer
    }
}

/// Coalesces rapid calls; only the last one within `delay` runs (on the given queue).
public final class Debouncer {
    private let delay: TimeInterval
    private let queue: DispatchQueue
    private var work: DispatchWorkItem?
    private let lock = NSLock()

    public init(delay: TimeInterval, queue: DispatchQueue = .main) {
        self.delay = delay
        self.queue = queue
    }

    public func call(_ block: @escaping () -> Void) {
        lock.lock()
        work?.cancel()
        let item = DispatchWorkItem(block: block)
        work = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    public func cancel() {
        lock.lock()
        work?.cancel()
        work = nil
        lock.unlock()
    }
}

/// Limits a call to at most once per `interval`, always delivering the latest value (trailing edge).
public final class Throttler {
    private let interval: TimeInterval
    private let queue: DispatchQueue
    private var lastFire = Date.distantPast
    private var pending: (() -> Void)?
    private var scheduled = false
    private let lock = NSLock()

    public init(interval: TimeInterval, queue: DispatchQueue = .main) {
        self.interval = interval
        self.queue = queue
    }

    public func call(_ block: @escaping () -> Void) {
        lock.lock()
        pending = block
        if scheduled { lock.unlock(); return }
        scheduled = true
        let wait = max(0, interval - Date().timeIntervalSince(lastFire))
        lock.unlock()
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let block = self.pending
            self.pending = nil
            self.scheduled = false
            self.lastFire = Date()
            self.lock.unlock()
            block?()
        }
    }
}

// MARK: - Math

extension Comparable {
    public func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

extension Double {
    /// "42%"
    public var percentString: String { "\(Int((self * 100).rounded()))%" }
}

// MARK: - Errors

/// Generic error with a user-facing message.
public struct EkranError: Error, LocalizedError, Sendable {
    public let message: String
    /// The user cancelled (e.g. dismissed the administrator password prompt): callers should not show an error.
    public let isCancellation: Bool
    public init(_ message: String, isCancellation: Bool = false) {
        self.message = message
        self.isCancellation = isCancellation
    }
    public var errorDescription: String? { message }
    public static var cancelled: EkranError { EkranError("Cancelled", isCancellation: true) }
}

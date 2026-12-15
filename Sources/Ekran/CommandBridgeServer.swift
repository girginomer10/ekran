import Foundation
import CryptoKit
import EkranCore

extension CommandBridge {
    /// Unsealed nudge the CLI posts when Ekran runs but the key file is missing or unreadable: the app re-creates the
    /// file if needed and adopts what is on disk. A forged nudge only makes the app re-check its own key file.
    static let keyCheckNotification = Notification.Name("app.ekran.command.check-key")
}

/// App side of the `ekran` command-line bridge.
///
/// Requests arrive as distributed notifications sealed with AES-GCM under the per-user key in
/// Application Support/Ekran/cli.key (see `CommandBridge`). The key is replaced at every launch, so requests sealed for
/// an earlier launch (possibly recorded by another process) no longer open. Anything that does not open with the key,
/// or is older than `CommandBridge.maximumRequestAge`, is ignored. Within the launch each request id runs at most
/// once: a repeat (the CLI re-posts while Ekran starts or is busy, or another process replays a captured request) is
/// answered from the cache or dropped. Responses are sealed too, so other processes can neither read nor forge them.
final class CommandBridgeServer: NSObject {
    /// A command whose completion has not arrived after this long is answered with an error, so a lost completion can
    /// never wedge the bridge. Far above the longest built-in wait (Sidecar connect, 20 s); the CLI gives up after 60 s.
    private static let commandWatchdog: TimeInterval = 90

    private let center = DistributedNotificationCenter.default()
    private var key: SymmetricKey?
    private var ledger = RequestLedger()
    private var lastRejectionLog = Date.distantPast
    private var isRunning = false
    /// Accepted requests waiting to run, oldest first. Commands run one at a time, each until its completion arrives.
    private var pending: [CommandRequest] = []
    /// The request whose completion is awaited (nil = idle).
    private var executing: UUID?
    private var watchdog: Timer?
    private var isScheduled = false

    func start() {
        guard !isRunning else { return }
        isRunning = true
        // Before listening: from now on only requests sealed for this launch open. If rotation fails, stay stopped
        // without attaching observers so an unrotated key on disk can never be adopted later.
        guard let rotated = CommandBridge.rotateKey() else {
            Log.error("cli", "Could not create \(CommandBridge.keyFileURL.path); the ekran command will not work until Ekran restarts")
            isRunning = false
            return
        }
        key = rotated
        center.addObserver(self, selector: #selector(handleRequest(_:)), name: CommandBridge.requestNotification,
                           object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(handleKeyCheck(_:)), name: CommandBridge.keyCheckNotification,
                           object: nil, suspensionBehavior: .deliverImmediately)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        center.removeObserver(self)
        watchdog?.invalidate()
        watchdog = nil
    }

    // MARK: - Handlers (main thread)

    @objc private func handleKeyCheck(_ notification: Notification) {
        guard let fresh = CommandBridge.prepareKey() else {
            Log.error("cli", "Could not re-create \(CommandBridge.keyFileURL.path)")
            return
        }
        if key.map({ !Self.same($0, fresh) }) ?? true { Log.info("cli", "Command-line key reloaded") }
        key = fresh
    }

    @objc private func handleRequest(_ notification: Notification) {
        guard let sealed = notification.object as? String, sealed.utf8.count <= 512 * 1024 else { return }
        guard let request = open(sealed) else {
            logRejection()
            return
        }
        switch ledger.state(of: request.id) {
        case .running:
            return // a re-post while the original is queued or executing; the original answers
        case .answered(let cachedResponse):
            if let cachedResponse { post(cachedResponse) }
            return
        case .new:
            break
        }
        ledger.begin(request.id)
        pending.append(request)
        scheduleNext()
    }

    /// Starts the next request from the main run loop rather than from this notification callback, which can be a GCD
    /// main-queue drain (anything a command presents from there would hold the main queue up). One command at a time:
    /// the next one starts only after the previous one's completion, so commands never overlap or nest.
    private func scheduleNext() {
        guard executing == nil, !isScheduled, !pending.isEmpty else { return }
        isScheduled = true
        MainRunLoop.perform(inModes: [.common]) { [weak self] in self?.runNext() }
    }

    private func runNext() {
        isScheduled = false
        guard executing == nil, !pending.isEmpty else { return }
        let request = pending.removeFirst()
        guard isRunning, let automation = Services.automation else {
            answer(request, with: CommandResponse(id: request.id, ok: false, error: "Ekran is quitting."))
            return
        }
        executing = request.id
        watchdog = MainRunLoop.schedule(after: Self.commandWatchdog, inModes: [.common]) { [weak self] in
            Log.error("cli", "Command '\(request.verb)' did not finish within \(Int(Self.commandWatchdog)) s")
            self?.complete(request, with: CommandResponse(id: request.id, ok: false,
                                                          error: "Ekran did not finish this command in time."))
        }
        // Asynchronous: commands that wait for hardware (Sidecar, DDC) return to the run loop meanwhile, so menus,
        // hotkeys and panels keep working. The completion arrives once, on the main thread.
        automation.execute(request) { [weak self] response in
            self?.complete(request, with: response)
        }
    }

    /// Ends the running command; a completion that arrives after the watchdog answered (or twice) is ignored.
    private func complete(_ request: CommandRequest, with response: CommandResponse) {
        guard executing == request.id else { return }
        executing = nil
        watchdog?.invalidate()
        watchdog = nil
        answer(request, with: response)
    }

    private func answer(_ request: CommandRequest, with response: CommandResponse) {
        let sealedResponse = key.flatMap { CommandBridge.sealResponse(response, key: $0) }
        ledger.finish(request.id, sealedResponse: sealedResponse)
        if let sealedResponse { post(sealedResponse) }
        scheduleNext()
    }

    // MARK: - Helpers

    private func open(_ sealed: String) -> CommandRequest? {
        if let key, let request = CommandBridge.openRequest(sealed, key: key) { return request }
        // The file is the source of truth: it may have been re-created since launch (deleted, then a key check).
        guard let disk = CommandBridge.loadKey(), key.map({ !Self.same($0, disk) }) ?? true,
              let request = CommandBridge.openRequest(sealed, key: disk) else { return nil }
        key = disk
        Log.info("cli", "Command-line key reloaded")
        return request
    }

    private func post(_ sealedResponse: String) {
        center.postNotificationName(CommandBridge.responseNotification, object: sealedResponse, userInfo: nil,
                                    deliverImmediately: true)
    }

    private func logRejection() {
        let now = Date()
        guard now.timeIntervalSince(lastRejectionLog) > 60 else { return }
        lastRejectionLog = now
        Log.warning("cli", "Ignored a command request that was not sealed with this Mac's Ekran key or has expired "
                    + "(an outdated ekran tool, or another process)")
    }

    private static func same(_ a: SymmetricKey, _ b: SymmetricKey) -> Bool {
        a.withUnsafeBytes { Data($0) } == b.withUnsafeBytes { Data($0) }
    }
}

/// Request ids handled in the last few minutes. Sealed requests expire after `CommandBridge.maximumRequestAge`, so
/// remembering ids a little longer than that makes every re-post or replay of a valid request harmless.
struct RequestLedger {
    enum State {
        case new
        case running
        /// Already executed; the sealed response when it is still cached (only the newest ones are kept).
        case answered(String?)
    }

    private struct Entry {
        var received: Date
        var running: Bool
        var sealedResponse: String?
    }

    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = [] // oldest first
    private let retention: TimeInterval = CommandBridge.maximumRequestAge + 60
    private let cachedResponseLimit = 64
    private let entryLimit = 20_000

    func state(of id: UUID) -> State {
        guard let entry = entries[id] else { return .new }
        return entry.running ? .running : .answered(entry.sealedResponse)
    }

    mutating func begin(_ id: UUID, now: Date = Date()) {
        prune(now: now)
        entries[id] = Entry(received: now, running: true, sealedResponse: nil)
        order.append(id)
    }

    mutating func finish(_ id: UUID, sealedResponse: String?) {
        entries[id]?.running = false
        entries[id]?.sealedResponse = sealedResponse
        // Keep payloads only for the newest requests; older ids stay known (never re-executed) without their answer.
        let evictIndex = order.count - cachedResponseLimit - 1
        if evictIndex >= 0 { entries[order[evictIndex]]?.sealedResponse = nil }
    }

    private mutating func prune(now: Date) {
        var dropped = 0
        while dropped < order.count {
            let id = order[dropped]
            if let entry = entries[id] {
                let expired = now.timeIntervalSince(entry.received) > retention
                let overflow = order.count - dropped > entryLimit
                guard (expired || overflow) && !entry.running else { break }
                entries[id] = nil
            }
            dropped += 1
        }
        if dropped > 0 { order.removeFirst(dropped) }
    }
}

import Foundation
import Combine
import CoreGraphics
import EkranCore
import EkranPrivate

/// DDC/CI hardware control of external monitors (brightness, contrast, volume, mute, input source, power…).
///
/// * Apple Silicon — the IOAVService of every external DCP port ("DCPAVServiceProxy", Location = External),
///   paired with its framebuffer and matched to a CGDirectDisplayID by registry-location / EDID scoring.
/// * Intel — the I2C buses of the display's IOFramebuffer (only used when the Mac has no IOAVService).
///
/// Every monitor has its own serial queue so I2C transactions never interleave, and consecutive transactions are
/// kept at least 50 ms apart. Rapid writes to the same (display, code) are coalesced: only the latest value is sent.
public final class DDCService: DDCServicing {
    static let logCategory = "ddc"

    private static let launchScanDelay: TimeInterval = 1.0
    private static let displayChangeScanDelay: TimeInterval = 1.5
    private static let wakeScanDelay: TimeInterval = 3.0
    private static let syncTimeout: TimeInterval = 10
    private static let stopDrainTimeout: TimeInterval = 1.0
    private static let probeCodes: [VCPCode] = [.brightness, .contrast, .audioVolume, .audioMute, .inputSource, .powerMode]
    private static let maxCapabilityFragments = 60
    private static let selfHealFailureThreshold = 3
    private static let selfHealMinimumInterval: TimeInterval = 30

    // MARK: State guarded by `lock`

    private let lock = NSLock()
    private var channels: [DisplayID: DDCChannel] = [:]
    /// Online displays that can never have DDC (built-in, virtual, AirPlay, Sidecar), from the last scan.
    private var excludedDisplays: Set<DisplayID> = []
    /// Per-monitor execution contexts keyed by physical path. Never removed, so queues survive rescans.
    private var ports: [String: DDCPort] = [:]
    private var pendingWrites: [WriteKey: PendingWrite] = [:]
    private var probeWaiters: [DisplayID: [(DDCProbeResult) -> Void]] = [:]
    private var capabilityWaiters: [DisplayID: [(Result<String, DDCError>) -> Void]] = [:]
    private var capabilitiesCache: [String: String] = [:]
    private var scanRequest = ScanRequest()
    /// display → port of the published channel map; nil until the first scan has finished.
    private var publishedMapping: [DisplayID: String]?
    /// When the most recent finished scan started (lastCompletedScanStart). Written on the main thread.
    private var completedScanStart: Date?
    private var lastSelfHealScan = Date.distantPast
    private var isStopped = false

    private let scanQueue = DispatchQueue(label: "app.ekran.ddc.scan", qos: .utility)

    // MARK: Main-thread state

    private var cancellables = Set<AnyCancellable>()
    private let displayChangeDebouncer = Debouncer(delay: DDCService.displayChangeScanDelay)
    private let wakeDebouncer = Debouncer(delay: DDCService.wakeScanDelay)

    public init() {}

    /// True once the first scan has published a channel map (even an empty one).
    public var hasCompletedInitialScan: Bool {
        lock.lock()
        defer { lock.unlock() }
        return publishedMapping != nil
    }

    /// When the most recent finished scan started; set on the main thread right before the brightness coordinator
    /// is asked to refresh. Every display online at that moment was considered by that scan.
    public var lastCompletedScanStart: Date? {
        lock.lock()
        defer { lock.unlock() }
        return completedScanStart
    }

    // MARK: - EkranService

    public func start() {
        lock.lock()
        isStopped = false
        lock.unlock()
        MainThread.run { [self] in
            guard cancellables.isEmpty else { return }
            let events = AppEvents.shared
            events.displaysChanged
                .sink { [weak self] change in self?.handleDisplaysChanged(change) }
                .store(in: &cancellables)
            events.systemDidWake.merge(with: events.screensDidWake)
                .sink { [weak self] _ in self?.handleWake() }
                .store(in: &cancellables)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchScanDelay) { [weak self] in
                self?.scheduleScan(reason: "launch")
            }
        }
        Log.info(Self.logCategory, "Started; looking for DDC channels in \(Self.launchScanDelay) s")
    }

    public func stop() {
        lock.lock()
        isStopped = true
        let activePorts = Array(ports.values)
        lock.unlock()

        MainThread.run { [self] in
            cancellables.removeAll()
            displayChangeDebouncer.cancel()
            wakeDebouncer.cancel()
        }

        // Let queued writes (e.g. a final brightness change) reach the monitors without holding up quit.
        let group = DispatchGroup()
        for port in activePorts {
            group.enter()
            port.queue.async { group.leave() }
        }
        if group.wait(timeout: .now() + Self.stopDrainTimeout) == .timedOut {
            Log.info(Self.logCategory, "Stopping before every queued DDC transaction finished")
        }

        lock.lock()
        channels.removeAll()
        publishedMapping = nil
        completedScanStart = nil
        lock.unlock()
        Log.info(Self.logCategory, "Stopped")
    }

    // MARK: - DDCServicing

    public func rescan() {
        scheduleScan(reason: "requested")
    }

    public func isAvailable(for id: DisplayID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return channels[id] != nil
    }

    public func read(_ code: VCPCode, for id: DisplayID, completion: @escaping (Result<VCPValue, DDCError>) -> Void) {
        guard let channel = channel(for: id) else {
            let error = unavailableError(for: id)
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }
        channel.port.queue.async { [weak self] in
            let result: Result<VCPValue, DDCError>
            if let self, let target = self.resolve(channel) {
                result = self.performRead(code, on: target)
            } else {
                result = .failure(.noService)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func write(_ code: VCPCode, value: UInt16, for id: DisplayID, completion: ((Result<Void, DDCError>) -> Void)?) {
        guard let channel = channel(for: id) else {
            let error = unavailableError(for: id)
            Log.debug(Self.logCategory, "Display \(id): cannot write \(code) — \(error.localizedDescription)")
            if let completion { DispatchQueue.main.async { completion(.failure(error)) } }
            return
        }
        enqueueWrite(code, value: value, on: channel, waiter: completion.map { WriteWaiter.main($0) })
    }

    public func readSync(_ code: VCPCode, for id: DisplayID) -> Result<VCPValue, DDCError> {
        warnIfMainThread("readSync")
        guard let channel = channel(for: id) else { return .failure(unavailableError(for: id)) }
        if channel.port.isCurrent { return performRead(code, on: channel) }

        let box = LockedBox<Result<VCPValue, DDCError>>()
        let done = DispatchSemaphore(value: 0)
        channel.port.queue.async { [weak self] in
            if let self, let target = self.resolve(channel) {
                box.value = self.performRead(code, on: target)
            } else {
                box.value = .failure(.noService)
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.syncTimeout) == .success else {
            Log.debug(Self.logCategory, "\(channel.logLabel): readSync(\(code)) timed out")
            return .failure(.timeout)
        }
        return box.value ?? .failure(.timeout)
    }

    public func writeSync(_ code: VCPCode, value: UInt16, for id: DisplayID) -> Result<Void, DDCError> {
        warnIfMainThread("writeSync")
        guard let channel = channel(for: id) else { return .failure(unavailableError(for: id)) }
        if channel.port.isCurrent { return performWrite(code, value: value, on: channel) }

        let box = LockedBox<Result<Void, DDCError>>()
        let done = DispatchSemaphore(value: 0)
        enqueueWrite(code, value: value, on: channel, waiter: .direct { result in
            box.value = result
            done.signal()
        })
        guard done.wait(timeout: .now() + Self.syncTimeout) == .success else {
            Log.debug(Self.logCategory, "\(channel.logLabel): writeSync(\(code)) timed out")
            return .failure(.timeout)
        }
        return box.value ?? .failure(.timeout)
    }

    public func probe(_ id: DisplayID, completion: @escaping (DDCProbeResult) -> Void) {
        guard let channel = channel(for: id) else {
            DispatchQueue.main.async { completion(DDCProbeResult()) }
            return
        }
        lock.lock()
        let running = probeWaiters[id] != nil
        probeWaiters[id, default: []].append(completion)
        lock.unlock()
        if !running { runProbeStep(ProbeJob(channel: channel)) }
    }

    public func capabilitiesString(for id: DisplayID, completion: @escaping (Result<String, DDCError>) -> Void) {
        guard let channel = channel(for: id) else {
            let error = unavailableError(for: id)
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }
        lock.lock()
        if let cached = capabilitiesCache[channel.monitorIdentity] {
            lock.unlock()
            DispatchQueue.main.async { completion(.success(cached)) }
            return
        }
        let running = capabilityWaiters[id] != nil
        capabilityWaiters[id, default: []].append(completion)
        lock.unlock()
        if !running { runCapabilitiesStep(CapabilitiesJob(channel: channel)) }
    }

    // MARK: - Channel lookup

    private func channel(for id: DisplayID) -> DDCChannel? {
        lock.lock()
        defer { lock.unlock() }
        return channels[id]
    }

    /// The channel a job queued on `channel.port` should use: the display's current channel when it still lives
    /// on the same port (a rescan may have refreshed the transport); nil when the display lost its channel or
    /// moved to another port.
    private func resolve(_ channel: DDCChannel) -> DDCChannel? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = channels[channel.displayID], current.port === channel.port else { return nil }
        return current
    }

    private func unavailableError(for id: DisplayID) -> DDCError {
        lock.lock()
        let excluded = excludedDisplays.contains(id)
        lock.unlock()
        // CGDisplayIsBuiltin returns -1 for unknown display IDs: only a definite 1 means built-in.
        return excluded || CGDisplayIsBuiltin(id) == 1 ? .notSupported : .noService
    }

    private func warnIfMainThread(_ api: String) {
        #if DEBUG
        if Thread.isMainThread {
            Log.warning(Self.logCategory, "\(api) was called on the main thread and blocks it until the monitor answers; use the asynchronous API")
        }
        #endif
    }

    // MARK: - Reads & writes (port queue)

    private func performRead(_ code: VCPCode, on channel: DDCChannel) -> Result<VCPValue, DDCError> {
        let result = DDCTransactions.readVCP(code.rawValue, transport: channel.transport, pacer: channel.port.pacer,
                                             label: channel.logLabel)
        switch result {
        case .success(let value):
            channel.recordSuccess()
            Log.debug(Self.logCategory, "\(channel.logLabel): \(code) = \(value.current) (max \(value.max))")
        case .failure(.unsupportedCode):
            channel.recordSuccess()
            Log.debug(Self.logCategory, "\(channel.logLabel): \(code) is not supported by the monitor")
        case .failure(let error):
            Log.debug(Self.logCategory, "\(channel.logLabel): reading \(code) failed — \(DDCTransactions.describe(error))")
            noteFailure(error, on: channel)
        }
        return result
    }

    private func performWrite(_ code: VCPCode, value: UInt16, on channel: DDCChannel) -> Result<Void, DDCError> {
        let result = DDCTransactions.writeVCP(code.rawValue, value: value, transport: channel.transport,
                                              pacer: channel.port.pacer, label: channel.logLabel)
        switch result {
        case .success:
            channel.recordSuccess()
            Log.debug(Self.logCategory, "\(channel.logLabel): \(code) ← \(value)")
        case .failure(let error):
            Log.debug(Self.logCategory, "\(channel.logLabel): writing \(code) ← \(value) failed — \(DDCTransactions.describe(error))")
            noteFailure(error, on: channel)
        }
        return result
    }

    /// Stores the value as the latest pending write for (display, code) and makes sure one job will send it.
    private func enqueueWrite(_ code: VCPCode, value: UInt16, on channel: DDCChannel, waiter: WriteWaiter?) {
        let key = WriteKey(display: channel.displayID, code: code.rawValue)
        lock.lock()
        let needsJob: Bool
        if var pending = pendingWrites[key] {
            pending.value = value
            if let waiter { pending.waiters.append(waiter) }
            pendingWrites[key] = pending
            needsJob = false
        } else {
            pendingWrites[key] = PendingWrite(value: value, waiters: waiter.map { [$0] } ?? [])
            needsJob = true
        }
        lock.unlock()
        guard needsJob else { return }
        let port = channel.port
        port.queue.async { [weak self] in self?.flushWrite(key, on: port) }
    }

    /// Sends the latest pending value for `key` (nothing if an earlier job already sent it).
    private func flushWrite(_ key: WriteKey, on port: DDCPort) {
        lock.lock()
        guard let pending = pendingWrites[key] else {
            lock.unlock()
            return
        }
        let current = channels[key.display]
        if let current, current.port !== port {
            // The display moved to another I2C path since the write was queued: continue on that port's queue.
            lock.unlock()
            let target = current.port
            target.queue.async { [weak self] in self?.flushWrite(key, on: target) }
            return
        }
        pendingWrites.removeValue(forKey: key)
        lock.unlock()

        guard let channel = current else {
            pending.waiters.forEach { $0.deliver(.failure(.noService)) }
            return
        }
        let result = performWrite(VCPCode(key.code), value: pending.value, on: channel)
        pending.waiters.forEach { $0.deliver(result) }
    }

    // MARK: - Probe (port queue, one read per job so writes are never held up for long)

    private func runProbeStep(_ job: ProbeJob) {
        job.channel.port.queue.async { [weak self] in
            guard let self else { return }
            guard let channel = self.resolve(job.channel) else {
                self.finishProbe(job)
                return
            }
            job.channel = channel
            let code = Self.probeCodes[job.index]
            job.record(code, self.performRead(code, on: channel))
            job.index += 1
            if job.index < Self.probeCodes.count, !job.readsUnavailable {
                self.runProbeStep(job)
            } else {
                self.finishProbe(job)
            }
        }
    }

    private func finishProbe(_ job: ProbeJob) {
        var result = job.result
        let id = job.channel.displayID
        lock.lock()
        // A matched channel means writes are expected to work even when every read failed (write-only monitors).
        result.assumedWritable = channels[id] != nil
        let waiters = probeWaiters.removeValue(forKey: id) ?? []
        lock.unlock()
        if job.readsUnavailable {
            Log.info(Self.logCategory, "\(job.channel.logLabel) does not answer DDC reads; treating it as write-only")
        }
        Log.info(Self.logCategory, "Probed \(job.channel.logLabel): \(Self.describe(result))")
        DispatchQueue.main.async { waiters.forEach { $0(result) } }
    }

    private static func describe(_ result: DDCProbeResult) -> String {
        func item(_ name: String, _ value: VCPValue?) -> String? {
            value.map { "\(name) \($0.current)/\($0.max)" }
        }
        let parts = [
            item("brightness", result.brightness), item("contrast", result.contrast), item("volume", result.volume),
            item("mute", result.mute), item("input", result.inputSource), item("power", result.powerMode),
        ].compactMap { $0 }
        if parts.isEmpty { return result.assumedWritable ? "no readable controls (write-only)" : "no DDC channel" }
        return parts.joined(separator: ", ")
    }

    // MARK: - Capabilities (port queue, one fragment per job)

    private func runCapabilitiesStep(_ job: CapabilitiesJob) {
        job.channel.port.queue.async { [weak self] in
            guard let self else { return }
            guard let channel = self.resolve(job.channel) else {
                self.finishCapabilities(job, .failure(.noService))
                return
            }
            job.channel = channel
            let fragment = DDCTransactions.readCapabilitiesFragment(offset: job.offset, transport: channel.transport,
                                                                     pacer: channel.port.pacer, label: channel.logLabel)
            job.fragments += 1
            switch fragment {
            case .success(let bytes) where bytes.isEmpty:
                channel.recordSuccess()
                self.finishCapabilities(job, .success(job.text))
            case .success(let bytes):
                channel.recordSuccess()
                job.data.append(contentsOf: bytes)
                job.offset &+= UInt16(truncatingIfNeeded: bytes.count)
                if job.fragments >= Self.maxCapabilityFragments {
                    Log.info(Self.logCategory, "\(channel.logLabel): capabilities string truncated after \(job.fragments) fragments")
                    self.finishCapabilities(job, .success(job.text))
                } else {
                    self.runCapabilitiesStep(job)
                }
            case .failure(let error):
                self.noteFailure(error, on: channel)
                if job.looksComplete {
                    Log.debug(Self.logCategory, "\(channel.logLabel): capabilities ended without an end marker")
                    self.finishCapabilities(job, .success(job.text))
                } else {
                    self.finishCapabilities(job, .failure(error))
                }
            }
        }
    }

    private func finishCapabilities(_ job: CapabilitiesJob, _ outcome: Result<String, DDCError>) {
        var result = outcome
        if case .success(let text) = outcome, text.isEmpty {
            // The monitor ended the string before sending any text: it does not provide one.
            Log.info(Self.logCategory, "\(job.channel.logLabel) returned an empty capabilities string")
            result = .failure(.unsupportedCode)
        }
        lock.lock()
        if case .success(let text) = result {
            capabilitiesCache[job.channel.monitorIdentity] = text
        }
        let waiters = capabilityWaiters.removeValue(forKey: job.channel.displayID) ?? []
        lock.unlock()
        switch result {
        case .success(let text):
            Log.info(Self.logCategory, "Capabilities of \(job.channel.logLabel) (\(job.fragments) fragments): \(text)")
        case .failure(let error):
            Log.debug(Self.logCategory, "Reading the capabilities of \(job.channel.logLabel) failed — \(DDCTransactions.describe(error))")
        }
        DispatchQueue.main.async { waiters.forEach { $0(result) } }
    }

    // MARK: - Failure handling

    /// Repeated I/O-level failures usually mean the IOAVService / framebuffer object went stale (display
    /// reconnected, sleep/wake): rebuild the channels, at most every 30 s.
    private func noteFailure(_ error: DDCError, on channel: DDCChannel) {
        switch error {
        case .writeFailed, .readFailed:
            break
        default:
            return // The path works; the monitor just did not answer usefully.
        }
        let failures = channel.recordIOFailure()
        guard failures >= Self.selfHealFailureThreshold else { return }
        lock.lock()
        let now = Date()
        let allowed = !isStopped && now.timeIntervalSince(lastSelfHealScan) >= Self.selfHealMinimumInterval
        if allowed { lastSelfHealScan = now }
        lock.unlock()
        guard allowed else { return }
        Log.info(Self.logCategory, "\(failures) consecutive I2C errors on \(channel.logLabel); rebuilding DDC channels")
        scheduleScan(reason: "I2C errors")
    }

    // MARK: - Display events (main thread)

    private func handleDisplaysChanged(_ change: DisplayChange) {
        guard !change.isEmpty else { return }
        // Displays that went offline lose their channel right away; the rescan below rebuilds everything else.
        // (CGDisplayIsOnline returns 0 for offline and -1 for unknown display IDs.)
        let offline = change.removed.map(\.id).filter { CGDisplayIsOnline($0) != 1 }
        if !offline.isEmpty { dropChannels(for: offline) }
        displayChangeDebouncer.call { [weak self] in
            self?.scheduleScan(reason: "displays changed")
        }
    }

    private func handleWake() {
        // DCP / framebuffer services can be re-created across sleep; give them time to settle.
        wakeDebouncer.call { [weak self] in
            self?.scheduleScan(reason: "wake")
        }
    }

    private func dropChannels(for ids: [DisplayID]) {
        lock.lock()
        var dropped: [DDCChannel] = []
        for id in ids {
            if let channel = channels.removeValue(forKey: id) { dropped.append(channel) }
            publishedMapping?.removeValue(forKey: id)
        }
        lock.unlock()
        for channel in dropped {
            Log.info(Self.logCategory, "Dropped the DDC channel of disconnected \(channel.logLabel)")
        }
    }

    // MARK: - Scanning (scan queue)

    private func scheduleScan(reason: String) {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        if !scanRequest.reasons.contains(reason) { scanRequest.reasons.append(reason) }
        let alreadyQueued = scanRequest.queued
        scanRequest.queued = true
        lock.unlock()
        guard !alreadyQueued else { return }
        scanQueue.async { [weak self] in self?.runScan() }
    }

    private func runScan() {
        lock.lock()
        let request = scanRequest
        scanRequest = ScanRequest()
        let stopped = isStopped
        lock.unlock()
        guard !stopped else { return }

        let started = DispatchTime.now()
        // Taken before the online display list is read: every display online now is part of this scan.
        let startDate = Date()
        // AppState and the other services are main-thread objects.
        let classification = MainThread.sync { DisplayCandidates.classify() }
        for (id, reason) in classification.excluded.sorted(by: { $0.key < $1.key }) {
            Log.debug(Self.logCategory, "Display \(id): no DDC (\(reason))")
        }

        let inventory = AVServiceDiscovery.scan()
        var matches: [ChannelMatch] = []
        if inventory.hasAVServices {
            let candidates = AVServiceDiscovery.candidates(from: inventory)
            for framebuffer in inventory.framebuffers where !framebuffer.hasDisplay {
                Log.debug(Self.logCategory, "Unused display port \(framebuffer.path)")
            }
            matches = ChannelMatcher.assign(candidates, to: classification.candidates)
            let matchedPorts = Set(matches.map(\.candidate.portID))
            for candidate in candidates where !matchedPorts.contains(candidate.portID) {
                Log.debug(Self.logCategory, "No display for DDC channel \(candidate.detail)")
            }
        } else {
            matches = classification.candidates.compactMap { IntelI2CDiscovery.match(for: $0) }
        }

        for match in matches {
            let score = match.score.map { "score \($0)" } ?? "direct"
            Log.info(Self.logCategory,
                     "DDC channel for \(match.display.logLabel): \(score) [\(match.reasons.joined(separator: ", "))] via \(match.candidate.detail)")
        }
        let matchedDisplays = Set(matches.map(\.display.id))
        for display in classification.candidates where !matchedDisplays.contains(display.id) {
            Log.info(Self.logCategory, "No DDC channel matched \(display.logLabel)")
        }

        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        install(matches, excluded: Set(classification.excluded.keys), request: request, startDate: startDate, elapsedMS: elapsed)
    }

    private func install(_ matches: [ChannelMatch], excluded: Set<DisplayID>, request: ScanRequest, startDate: Date,
                         elapsedMS: Int) {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        var updated: [DisplayID: DDCChannel] = [:]
        for match in matches {
            let port = portLocked(for: match.candidate.portID)
            updated[match.display.id] = DDCChannel(displayID: match.display.id, displayName: match.display.name, port: port,
                                                   transport: match.candidate.transport, monitorIdentity: match.monitorIdentity)
        }
        channels = updated
        excludedDisplays = excluded
        let mapping = updated.mapValues { $0.port.identifier }
        let changed = publishedMapping != mapping
        publishedMapping = mapping
        lock.unlock()

        Log.info(Self.logCategory,
                 "Scan (\(request.reasons.joined(separator: ", "))) took \(elapsedMS) ms: \(updated.count) DDC channel(s)\(changed ? "" : ", unchanged")")
        // After EVERY scan, also one that changed nothing: an external display waiting for DDC discovery learns that
        // it had its chance (no channel now means none) and stops waiting, and changed channels are picked up.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stopped = self.isStopped
            if !stopped { self.completedScanStart = startDate }
            self.lock.unlock()
            guard !stopped else { return }
            Services.brightness?.refreshAll()
        }
    }

    private func portLocked(for identifier: String) -> DDCPort {
        if let port = ports[identifier] { return port }
        let port = DDCPort(identifier: identifier, index: ports.count)
        ports[identifier] = port
        return port
    }
}

// MARK: - Supporting types

private struct WriteKey: Hashable {
    let display: DisplayID
    let code: UInt8
}

private enum WriteWaiter {
    /// Asynchronous API: completion on the main thread.
    case main((Result<Void, DDCError>) -> Void)
    /// Blocking API: called on the port queue (the caller is waiting on a semaphore, possibly on the main thread).
    case direct((Result<Void, DDCError>) -> Void)

    func deliver(_ result: Result<Void, DDCError>) {
        switch self {
        case .main(let completion): DispatchQueue.main.async { completion(result) }
        case .direct(let completion): completion(result)
        }
    }
}

private struct PendingWrite {
    var value: UInt16
    var waiters: [WriteWaiter]
}

private struct ScanRequest {
    var queued = false
    var reasons: [String] = []
}

/// State of a running probe; touched only from its port's queue.
private final class ProbeJob {
    var channel: DDCChannel
    var index = 0
    var result = DDCProbeResult()
    private var answered = 0
    private var silent = 0

    init(channel: DDCChannel) {
        self.channel = channel
    }

    func record(_ code: VCPCode, _ outcome: Result<VCPValue, DDCError>) {
        switch outcome {
        case .success(let value):
            answered += 1
            switch code {
            case .brightness: result.brightness = value
            case .contrast: result.contrast = value
            case .audioVolume: result.volume = value
            case .audioMute: result.mute = value
            case .inputSource: result.inputSource = value
            case .powerMode: result.powerMode = value
            default: break
            }
        case .failure(.unsupportedCode):
            answered += 1
        case .failure:
            silent += 1
        }
    }

    /// The first reads got no answer at all: the monitor does not answer reads (write-only), skip the rest.
    var readsUnavailable: Bool { answered == 0 && silent >= 2 }
}

/// State of a running capabilities read; touched only from its port's queue.
private final class CapabilitiesJob {
    var channel: DDCChannel
    var data: [UInt8] = []
    var offset: UInt16 = 0
    var fragments = 0

    init(channel: DDCChannel) {
        self.channel = channel
    }

    var text: String {
        String(decoding: data.filter { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Partial data that already holds the whole VCP list (monitors that end without an empty fragment).
    var looksComplete: Bool {
        let text = self.text
        return text.contains("vcp(") && text.hasSuffix(")")
    }
}

/// Thread-safe holder for results handed from a port queue to a blocked caller.
private final class LockedBox<Value> {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

import Foundation
import EkranCore

// MARK: - Transport

/// A physical I2C path to one monitor. Implementations only move bytes; pacing, retries and reply decoding
/// live in `DDCTransactions`. Every call happens on the owning port's serial queue.
protocol DDCTransport: AnyObject {
    /// Short description for logs, e.g. "IOAVService".
    var kindDescription: String { get }

    /// Sends a framed host → display message `repeats` times (~10 ms apart). Succeeds if any send succeeded.
    func send(_ message: [UInt8], repeats: Int) -> Result<Void, DDCError>

    /// Sends a request `repeats` times, waits `replyDelay`, then reads `replyLength` bytes.
    /// `accept` tells whether a reply buffer is a well-formed message from a display; transports with several
    /// candidate buses use it to find the bus the monitor answers on.
    func exchange(_ message: [UInt8], repeats: Int, replyLength: Int, replyDelay: TimeInterval,
                  accept: ([UInt8]) -> Bool) -> Result<[UInt8], DDCError>
}

// MARK: - Timing

enum DDCTiming {
    /// Gap between the repeated sends of one request (some monitors drop single messages).
    static let repeatGap: TimeInterval = 0.010
    /// How many times every request is sent.
    static let requestRepeats = 2
    /// Pause after a failed attempt before retrying.
    static let retryPause: TimeInterval = 0.020
    /// Post-write wait before reading the reply, one entry per attempt.
    static let replyDelays: [TimeInterval] = [0.050, 0.080, 0.120, 0.160]
    /// Minimum quiet time between two transactions to the same monitor.
    static let transactionGap: TimeInterval = 0.050

    static func sleep(_ seconds: TimeInterval) {
        guard seconds > 0 else { return }
        usleep(useconds_t(min(seconds, 5) * 1_000_000))
    }
}

/// Keeps consecutive DDC/CI transactions to one monitor at least `DDCTiming.transactionGap` apart
/// (DDC/CI asks hosts to wait 40–50 ms after a reply or a Set VCP before sending the next message).
/// Used only from the port's serial queue.
final class DDCPacer {
    private var lastActivity: UInt64?

    func waitForTurn() {
        guard let last = lastActivity else { return }
        let gap = UInt64(DDCTiming.transactionGap * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        let earliest = last &+ gap
        if now < earliest {
            DDCTiming.sleep(TimeInterval(earliest - now) / 1_000_000_000)
        }
    }

    func markActivity() {
        lastActivity = DispatchTime.now().uptimeNanoseconds
    }
}

// MARK: - Port & channel

/// Serial execution context of one physical DDC path (one monitor). Ports are keyed by the registry path of the
/// AV service / framebuffer and live as long as the service, so transactions to a monitor never interleave,
/// even while channels are being rebuilt by a rescan.
final class DDCPort {
    let identifier: String
    let queue: DispatchQueue
    let pacer = DDCPacer()
    private let queueKey = DispatchSpecificKey<Bool>()

    init(identifier: String, index: Int) {
        self.identifier = identifier
        queue = DispatchQueue(label: "app.ekran.ddc.port\(index)", qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: true)
    }

    /// True when the caller is running on this port's queue.
    var isCurrent: Bool { DispatchQueue.getSpecific(key: queueKey) == true }
}

/// A DDC channel matched to one online display.
final class DDCChannel {
    let displayID: DisplayID
    let displayName: String
    let port: DDCPort
    let transport: DDCTransport
    /// Identifies the monitor on this port (capabilities cache key).
    let monitorIdentity: String

    private let lock = NSLock()
    private var consecutiveIOFailures = 0

    init(displayID: DisplayID, displayName: String, port: DDCPort, transport: DDCTransport, monitorIdentity: String) {
        self.displayID = displayID
        self.displayName = displayName
        self.port = port
        self.transport = transport
        self.monitorIdentity = monitorIdentity
    }

    var logLabel: String { "display \(displayID) (\(displayName))" }

    func recordSuccess() {
        lock.lock()
        consecutiveIOFailures = 0
        lock.unlock()
    }

    /// Counts transport-level (IOReturn) failures; returns the number of consecutive failures.
    func recordIOFailure() -> Int {
        lock.lock()
        defer { lock.unlock() }
        consecutiveIOFailures += 1
        return consecutiveIOFailures
    }
}

// MARK: - Transactions

/// DDC/CI transactions with pacing and retries, independent of the transport.
enum DDCTransactions {
    /// Get VCP Feature: up to 4 attempts, increasing the post-write wait (50 → 80 → 120 → 160 ms).
    static func readVCP(_ code: UInt8, transport: DDCTransport, pacer: DDCPacer, label: String) -> Result<VCPValue, DDCError> {
        let request = DDCPacket.getVCPRequest(code)
        var lastError: DDCError = .timeout
        var nullReplies = 0

        for (attempt, delay) in DDCTiming.replyDelays.enumerated() {
            if attempt > 0 { DDCTiming.sleep(DDCTiming.retryPause) }
            pacer.waitForTurn()
            let exchanged = transport.exchange(request, repeats: DDCTiming.requestRepeats,
                                               replyLength: DDCPacket.vcpReplyLength, replyDelay: delay) { reply in
                DDCPacket.parseVCPReply(reply, code: code).isFromDisplay
            }
            pacer.markActivity()

            let reply: [UInt8]
            switch exchanged {
            case .failure(let error):
                lastError = error
                Log.debug(DDCService.logCategory, "\(label): VCP 0x\(hex(code)) attempt \(attempt + 1) — \(describe(error))")
                continue
            case .success(let bytes):
                reply = bytes
            }

            switch DDCPacket.parseVCPReply(reply, code: code) {
            case .value(let value):
                if attempt > 0 {
                    Log.debug(DDCService.logCategory, "\(label): VCP 0x\(hex(code)) answered on attempt \(attempt + 1)")
                }
                return .success(VCPValue(current: value.current, max: value.maximum))
            case .unsupported:
                return .failure(.unsupportedCode)
            case .nullMessage:
                nullReplies += 1
                lastError = .timeout
                Log.debug(DDCService.logCategory, "\(label): VCP 0x\(hex(code)) attempt \(attempt + 1) — null message")
            case .noAnswer:
                lastError = .timeout
                Log.debug(DDCService.logCategory, "\(label): VCP 0x\(hex(code)) attempt \(attempt + 1) — no answer")
            case .invalid(let reason):
                lastError = .invalidReply
                Log.debug(DDCService.logCategory, "\(label): VCP 0x\(hex(code)) attempt \(attempt + 1) — \(reason)")
            }
        }
        // A display that answers every attempt with a null message is telling us it has nothing for this code.
        if nullReplies == DDCTiming.replyDelays.count { return .failure(.unsupportedCode) }
        return .failure(lastError)
    }

    /// Set VCP Feature: the packet is sent twice ~10 ms apart (no reply). If every send fails at the I/O level,
    /// one more round is tried before reporting writeFailed.
    static func writeVCP(_ code: UInt8, value: UInt16, transport: DDCTransport, pacer: DDCPacer, label: String) -> Result<Void, DDCError> {
        let message = DDCPacket.setVCPRequest(code, value: value)
        pacer.waitForTurn()
        var result = transport.send(message, repeats: DDCTiming.requestRepeats)
        if case .failure(let error) = result {
            Log.debug(DDCService.logCategory, "\(label): writing VCP 0x\(hex(code)) failed (\(describe(error))), retrying")
            DDCTiming.sleep(DDCTiming.retryPause)
            result = transport.send(message, repeats: DDCTiming.requestRepeats)
        }
        pacer.markActivity()
        return result
    }

    /// One capabilities fragment at `offset`. An empty array marks the end of the string. Retried like reads.
    static func readCapabilitiesFragment(offset: UInt16, transport: DDCTransport, pacer: DDCPacer, label: String) -> Result<[UInt8], DDCError> {
        let request = DDCPacket.capabilitiesRequest(offset: offset)
        var lastError: DDCError = .timeout

        for (attempt, delay) in DDCTiming.replyDelays.enumerated() {
            if attempt > 0 { DDCTiming.sleep(DDCTiming.retryPause) }
            pacer.waitForTurn()
            let exchanged = transport.exchange(request, repeats: DDCTiming.requestRepeats,
                                               replyLength: DDCPacket.capabilitiesReplyLength, replyDelay: delay) { reply in
                DDCPacket.parseCapabilitiesReply(reply, offset: offset).isFromDisplay
            }
            pacer.markActivity()

            let reply: [UInt8]
            switch exchanged {
            case .failure(let error):
                lastError = error
                Log.debug(DDCService.logCategory, "\(label): capabilities @\(offset) attempt \(attempt + 1) — \(describe(error))")
                continue
            case .success(let bytes):
                reply = bytes
            }

            switch DDCPacket.parseCapabilitiesReply(reply, offset: offset) {
            case .value(let data):
                return .success(data)
            case .unsupported:
                return .failure(.unsupportedCode)
            case .nullMessage, .noAnswer:
                lastError = .timeout
                Log.debug(DDCService.logCategory, "\(label): capabilities @\(offset) attempt \(attempt + 1) — no answer")
            case .invalid(let reason):
                lastError = .invalidReply
                Log.debug(DDCService.logCategory, "\(label): capabilities @\(offset) attempt \(attempt + 1) — \(reason)")
            }
        }
        return .failure(lastError)
    }

    static func describe(_ error: DDCError) -> String {
        switch error {
        case .writeFailed(let status): return "I2C write error \(IOKitStatus.describe(status))"
        case .readFailed(let status): return "I2C read error \(IOKitStatus.describe(status))"
        default: return error.errorDescription ?? "\(error)"
        }
    }

    private static func hex(_ byte: UInt8) -> String { String(format: "%02X", byte) }
}

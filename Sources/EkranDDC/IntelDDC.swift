import Foundation
import IOKit
import IOKit.i2c
import IOKit.graphics
import CoreGraphics
import EkranCore
import EkranPrivate

// MARK: - IOFramebuffer I2C transport

/// DDC/CI over the I2C buses of an IOFramebuffer (Intel Macs). Only used when the Mac has no IOAVService.
///
/// Each request is an IOI2CRequest: sendAddress 0x6E, simple send transaction, sendBuffer = [0x51, 0x80|n,
/// payload…, checksum]; reads add replyAddress 0x6F / replySubAddress 0x51 with a DDC/CI reply transaction
/// (or a simple one when the bus does not support DDC/CI replies) and minReplyDelay in absolute-time units.
/// Every bus of the framebuffer is tried until the monitor answers; the working bus is remembered.
final class IntelI2CTransport: DDCTransport {
    private enum ReplyMode: Equatable {
        case none, ddcci, simple
    }

    private let framebuffer: io_service_t
    private let busCount: Int
    private var preferredBus: Int?
    private var replyModeByBus: [Int: ReplyMode] = [:]

    var kindDescription: String {
        preferredBus.map { "IOFramebuffer I2C bus \($0)" } ?? "IOFramebuffer I2C"
    }

    /// Takes ownership of one reference to `framebuffer` (released on failure and in deinit).
    init?(framebuffer: io_service_t) {
        var count: IOItemCount = 0
        guard IOFBGetI2CInterfaceCount(framebuffer, &count) == KERN_SUCCESS, count > 0 else {
            IOObjectRelease(framebuffer)
            return nil
        }
        self.framebuffer = framebuffer
        busCount = Int(count)
    }

    deinit {
        IOObjectRelease(framebuffer)
    }

    private var busOrder: [Int] {
        guard let preferred = preferredBus else { return Array(0..<busCount) }
        return [preferred] + (0..<busCount).filter { $0 != preferred }
    }

    func send(_ message: [UInt8], repeats: Int) -> Result<Void, DDCError> {
        let bytes = [DDCPacket.hostSourceAddress] + message
        var lastStatus = IOKitStatus.noDevice
        for bus in busOrder {
            var delivered = false
            for index in 0..<max(1, repeats) {
                if index > 0 { DDCTiming.sleep(DDCTiming.repeatGap) }
                var noReply: [UInt8] = []
                let status = perform(bus: bus, send: bytes, reply: &noReply, mode: .none, replyDelay: 0)
                if status == IOKitStatus.success {
                    delivered = true
                } else {
                    lastStatus = status
                }
            }
            if delivered {
                preferredBus = bus
                return .success(())
            }
        }
        return .failure(.writeFailed(lastStatus))
    }

    func exchange(_ message: [UInt8], repeats: Int, replyLength: Int, replyDelay: TimeInterval,
                  accept: ([UInt8]) -> Bool) -> Result<[UInt8], DDCError> {
        let bytes = [DDCPacket.hostSourceAddress] + message
        var lastStatus = IOKitStatus.noDevice
        var lastReply: [UInt8]?
        for bus in busOrder {
            // Repeat the request like the IOAVService path; the final send is combined with the reply read.
            for _ in 1..<max(1, repeats) {
                var noReply: [UInt8] = []
                _ = perform(bus: bus, send: bytes, reply: &noReply, mode: .none, replyDelay: 0)
                DDCTiming.sleep(DDCTiming.repeatGap)
            }
            var reply = [UInt8](repeating: 0, count: replyLength)
            var mode = replyMode(forBus: bus)
            var status = perform(bus: bus, send: bytes, reply: &reply, mode: mode, replyDelay: replyDelay)
            if status == IOKitStatus.unsupportedMode, mode == .ddcci {
                // The bus cannot parse DDC/CI replies itself: read the raw bytes instead.
                mode = .simple
                replyModeByBus[bus] = .simple
                reply = [UInt8](repeating: 0, count: replyLength)
                status = perform(bus: bus, send: bytes, reply: &reply, mode: mode, replyDelay: replyDelay)
            }
            guard status == IOKitStatus.success else {
                lastStatus = status
                continue
            }
            if accept(reply) {
                preferredBus = bus
                return .success(reply)
            }
            lastReply = reply
        }
        if let lastReply { return .success(lastReply) }
        return .failure(.readFailed(lastStatus))
    }

    /// DDC/CI replies when the bus advertises them (IOI2CTransactionTypes), otherwise simple reads.
    private func replyMode(forBus bus: Int) -> ReplyMode {
        if let known = replyModeByBus[bus] { return known }
        var mode = ReplyMode.ddcci
        var interface: io_service_t = IO_OBJECT_NULL
        if IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface) == KERN_SUCCESS, interface != IO_OBJECT_NULL {
            if let types = (IORegistry.property(kIOI2CTransactionTypesKey, of: interface) as? NSNumber)?.uint64Value, types != 0 {
                if types & (UInt64(1) << UInt64(kIOI2CDDCciReplyTransactionType)) != 0 {
                    mode = .ddcci
                } else if types & (UInt64(1) << UInt64(kIOI2CSimpleTransactionType)) != 0 {
                    mode = .simple
                }
            }
            IOObjectRelease(interface)
        }
        replyModeByBus[bus] = mode
        return mode
    }

    private func perform(bus: Int, send: [UInt8], reply: inout [UInt8], mode: ReplyMode, replyDelay: TimeInterval) -> IOReturn {
        var interface: io_service_t = IO_OBJECT_NULL
        let copied = IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface)
        guard copied == KERN_SUCCESS, interface != IO_OBJECT_NULL else {
            return copied == KERN_SUCCESS ? IOKitStatus.noDevice : copied
        }
        defer { IOObjectRelease(interface) }

        var connect: IOI2CConnectRef?
        let opened = IOI2CInterfaceOpen(interface, IOOptionBits(), &connect)
        guard opened == KERN_SUCCESS, let connect else {
            return opened == KERN_SUCCESS ? IOKitStatus.noDevice : opened
        }
        defer { IOI2CInterfaceClose(connect, IOOptionBits()) }

        var sendBuffer = send
        let replyCount = reply.count
        let minReplyDelay = Self.absoluteTime(replyDelay)
        return sendBuffer.withUnsafeMutableBytes { sendRaw -> IOReturn in
            reply.withUnsafeMutableBytes { replyRaw -> IOReturn in
                var request = IOI2CRequest()
                request.commFlags = 0
                request.sendAddress = UInt32(DDCPacket.displayWriteAddress)
                request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                request.sendBuffer = vm_address_t(UInt(bitPattern: sendRaw.baseAddress))
                request.sendBytes = UInt32(sendRaw.count)
                switch mode {
                case .none:
                    request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
                    request.replyBytes = 0
                case .ddcci, .simple:
                    request.replyTransactionType = IOOptionBits(mode == .ddcci ? kIOI2CDDCciReplyTransactionType : kIOI2CSimpleTransactionType)
                    request.replyAddress = UInt32(DDCPacket.displayReadAddress)
                    request.replySubAddress = DDCPacket.hostSourceAddress
                    request.replyBuffer = vm_address_t(UInt(bitPattern: replyRaw.baseAddress))
                    request.replyBytes = UInt32(replyCount)
                    request.minReplyDelay = minReplyDelay
                }
                let started = IOI2CSendRequest(connect, IOOptionBits(), &request)
                return started == KERN_SUCCESS ? request.result : started
            }
        }
    }

    /// Converts seconds to mach absolute-time units (IOI2CRequest.minReplyDelay is "absolute time").
    private static let absolutePerNanosecond: Double = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.numer > 0 else { return 1 }
        return Double(info.denom) / Double(info.numer)
    }()

    private static func absoluteTime(_ seconds: TimeInterval) -> UInt64 {
        UInt64(max(0, seconds) * 1_000_000_000 * absolutePerNanosecond)
    }
}

// MARK: - Discovery

/// Finds the IOFramebuffer of a display and wraps its I2C buses.
enum IntelI2CDiscovery {
    static func match(for display: DisplayIdentity) -> ChannelMatch? {
        var framebuffer = EKCGDisplayIOServicePort(display.id)
        var method = "CGDisplayIOServicePort"
        if framebuffer != IO_OBJECT_NULL {
            IOObjectRetain(framebuffer) // CoreGraphics owns the port; keep our own reference.
        } else {
            framebuffer = findFramebuffer(for: display)
            method = "IOFramebuffer match"
        }
        guard framebuffer != IO_OBJECT_NULL else {
            Log.debug(DDCService.logCategory, "No IOFramebuffer found for \(display.logLabel)")
            return nil
        }
        let path = IORegistry.path(of: framebuffer) ?? "IOFramebuffer-\(display.vendor)-\(display.product)-\(display.id)"
        guard let transport = IntelI2CTransport(framebuffer: framebuffer) else {
            Log.debug(DDCService.logCategory, "Framebuffer \(path) of \(display.logLabel) has no I2C bus")
            return nil
        }
        let candidate = ChannelCandidate(portID: path, transport: transport, framebuffer: nil, order: 0,
                                         detail: "IOFramebuffer I2C \(path)")
        return ChannelMatch(display: display, candidate: candidate, score: nil, reasons: [method])
    }

    /// Returns a retained IOFramebuffer service driving `display` (IO_OBJECT_NULL if none).
    private static func findFramebuffer(for display: DisplayIdentity) -> io_service_t {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"), &iterator) == KERN_SUCCESS else {
            return IO_OBJECT_NULL
        }
        defer { IOObjectRelease(iterator) }

        var best: io_service_t = IO_OBJECT_NULL
        var bestScore = 0
        while true {
            let service = IOIteratorNext(iterator)
            if service == IO_OBJECT_NULL { break }
            let score = matchScore(service, display)
            if score > bestScore {
                if best != IO_OBJECT_NULL { IOObjectRelease(best) }
                best = service
                bestScore = score
            } else {
                IOObjectRelease(service)
            }
        }
        return best
    }

    private static func matchScore(_ framebuffer: io_service_t, _ display: DisplayIdentity) -> Int {
        guard let unmanaged = IODisplayCreateInfoDictionary(framebuffer, IOOptionBits(kIODisplayOnlyPreferredName)) else { return 0 }
        guard let info = unmanaged.takeRetainedValue() as NSDictionary as? [String: Any] else { return 0 }
        if let location = info[kIODisplayLocationKey] as? String, let target = display.ioLocation,
           IORegistry.normalizedPath(location) == IORegistry.normalizedPath(target) {
            return 100
        }
        let vendor = (info[kDisplayVendorID] as? NSNumber)?.uint32Value
        let product = (info[kDisplayProductID] as? NSNumber)?.uint32Value
        guard vendor == display.vendor, product == display.product else { return 0 }
        var score = 2
        if let serial = (info[kDisplaySerialNumber] as? NSNumber)?.uint32Value,
           DisplayIdentity.isMeaningfulSerial(serial), serial == display.serial {
            score += 1
        }
        return score
    }
}

import Foundation
import IOKit
import EkranCore
import EkranPrivate

// MARK: - IOAVService transport

/// DDC/CI over the DCP AV service of an external port (Apple Silicon).
///
/// Requests: IOAVServiceWriteI2C(service, 0x37, 0x51, frame) where frame = [0x80|n, payload…, checksum].
/// Replies:  IOAVServiceReadI2C(service, 0x37, 0, buffer) after the post-write wait.
final class AVServiceTransport: DDCTransport {
    let kindDescription = "IOAVService"
    private let service: CFTypeRef

    init(service: CFTypeRef) {
        self.service = service
    }

    func send(_ message: [UInt8], repeats: Int) -> Result<Void, DDCError> {
        var delivered = false
        var lastStatus = IOKitStatus.success
        for index in 0..<max(1, repeats) {
            if index > 0 { DDCTiming.sleep(DDCTiming.repeatGap) }
            let status = write(message)
            if status == IOKitStatus.success {
                delivered = true
            } else {
                lastStatus = status
            }
        }
        return delivered ? .success(()) : .failure(.writeFailed(lastStatus))
    }

    func exchange(_ message: [UInt8], repeats: Int, replyLength: Int, replyDelay: TimeInterval,
                  accept: ([UInt8]) -> Bool) -> Result<[UInt8], DDCError> {
        if case .failure(let error) = send(message, repeats: repeats) {
            return .failure(error)
        }
        DDCTiming.sleep(replyDelay)
        var reply = [UInt8](repeating: 0, count: replyLength)
        let status = reply.withUnsafeMutableBytes { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return IOKitStatus.badArgument }
            return EKIOAVServiceReadI2C(service, DDCPacket.displayAddress7Bit, 0, base, UInt32(buffer.count))
        }
        guard status == IOKitStatus.success else { return .failure(.readFailed(status)) }
        return .success(reply)
    }

    private func write(_ message: [UInt8]) -> IOReturn {
        var buffer = message
        return buffer.withUnsafeMutableBytes { raw -> IOReturn in
            guard let base = raw.baseAddress else { return IOKitStatus.badArgument }
            return EKIOAVServiceWriteI2C(service, DDCPacket.displayAddress7Bit, UInt32(DDCPacket.hostSourceAddress),
                                         base, UInt32(raw.count))
        }
    }
}

// MARK: - Registry records

/// A framebuffer registry entry ("AppleCLCD2" / "IOMobileFramebufferShim") and what it knows about its display.
struct FramebufferRecord {
    var order: Int
    var path: String
    /// "dispextN" / "dispN" component shared with the port's DCPAVServiceProxy path.
    var portToken: String?
    var edidUUID: String?
    var manufacturerID: String?
    var legacyManufacturerID: UInt32?
    var productID: UInt32?
    var productName: String?
    var serialNumber: UInt32?
    var alphanumericSerial: String?
    var week: Int?
    var year: Int?

    /// Framebuffers without an EDID UUID (or product attributes) drive no display: unused ports.
    var hasDisplay: Bool { edidUUID != nil || productName != nil }

    var summary: String {
        var parts = [path]
        if let edidUUID { parts.append("EDID UUID \(edidUUID)") }
        if let productName { parts.append("\"\(productName)\"") }
        return parts.joined(separator: ", ")
    }
}

/// An I2C channel found during discovery, not yet matched to a display.
struct ChannelCandidate {
    /// Stable identity of the physical path (registry path); keys the per-monitor queue.
    let portID: String
    let transport: DDCTransport
    /// Framebuffer the channel belongs to (Apple Silicon); nil for Intel framebuffer channels.
    let framebuffer: FramebufferRecord?
    /// Registry iteration order (deterministic tie-breaking).
    let order: Int
    /// Human-readable description for logs.
    let detail: String
}

// MARK: - Discovery

/// Walks the IORegistry service plane for DCP framebuffers and their external AV service proxies.
enum AVServiceDiscovery {
    static let framebufferNames: Set<String> = ["AppleCLCD2", "IOMobileFramebufferShim"]
    static let proxyName = "DCPAVServiceProxy"

    struct Proxy {
        let order: Int
        let path: String
        let portToken: String?
        let service: CFTypeRef
    }

    struct Inventory {
        var framebuffers: [FramebufferRecord] = []
        var proxies: [Proxy] = []
        /// Any DCPAVServiceProxy exists (internal or external): DDC goes through IOAVService on this Mac,
        /// never through IOFramebuffer I2C.
        var hasAVServices = false
    }

    static func scan() -> Inventory {
        // The registry changes while displays (dis)connect; an invalidated iterator may have skipped entries.
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            let (inventory, complete) = scanOnce()
            if complete || attempt == maxAttempts { return inventory }
            Log.debug(DDCService.logCategory, "IORegistry changed during the scan; retrying (\(attempt)/\(maxAttempts - 1))")
            DDCTiming.sleep(0.1)
        }
        return Inventory()
    }

    /// One registry walk. `complete` is false when the registry changed underneath the iterator.
    private static func scanOnce() -> (inventory: Inventory, complete: Bool) {
        var inventory = Inventory()
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else {
            Log.debug(DDCService.logCategory, "IORegistry root entry unavailable")
            return (inventory, true)
        }
        defer { IOObjectRelease(root) }

        var iterator = io_iterator_t()
        let status = IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
        guard status == KERN_SUCCESS else {
            Log.debug(DDCService.logCategory, "IORegistry iteration failed (\(IOKitStatus.describe(status)))")
            return (inventory, true)
        }
        defer { IOObjectRelease(iterator) }

        var order = 0
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(entry) }
            order += 1
            guard let name = IORegistry.name(of: entry) else { continue }

            if framebufferNames.contains(name) {
                guard let path = IORegistry.path(of: entry) else { continue }
                inventory.framebuffers.append(framebufferRecord(entry, path: path, order: order))
            } else if name == proxyName {
                inventory.hasAVServices = true
                let location = IORegistry.property("Location", of: entry) as? String
                guard location == "External" else { continue }
                guard let path = IORegistry.path(of: entry) else { continue }
                guard let service = EKIOAVServiceCreateWithService(entry) else {
                    Log.debug(DDCService.logCategory, "IOAVServiceCreateWithService failed for \(path)")
                    continue
                }
                inventory.proxies.append(Proxy(order: order, path: path, portToken: portToken(in: path), service: service))
            }
        }
        return (inventory, IOIteratorIsValid(iterator) != 0)
    }

    private static func framebufferRecord(_ entry: io_registry_entry_t, path: String, order: Int) -> FramebufferRecord {
        var record = FramebufferRecord(order: order, path: path, portToken: portToken(in: path))
        if let uuid = IORegistry.property("EDID UUID", of: entry) as? String, !uuid.isEmpty {
            record.edidUUID = uuid
        }
        if let attributes = IORegistry.property("DisplayAttributes", of: entry) as? [String: Any],
           let product = attributes["ProductAttributes"] as? [String: Any] {
            record.manufacturerID = product["ManufacturerID"] as? String
            record.legacyManufacturerID = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value
            record.productID = (product["ProductID"] as? NSNumber)?.uint32Value
            if let name = product["ProductName"] as? String, !name.isEmpty { record.productName = name }
            record.serialNumber = (product["SerialNumber"] as? NSNumber)?.uint32Value
            record.alphanumericSerial = product["AlphanumericSerialNumber"] as? String
            record.week = (product["WeekOfManufacture"] as? NSNumber)?.intValue
            record.year = (product["YearOfManufacture"] as? NSNumber)?.intValue
        }
        return record
    }

    /// Pairs every external proxy with its framebuffer: by the shared "dispextN"/"dispN" path component first,
    /// then by registry order (a proxy follows its framebuffer).
    static func candidates(from inventory: Inventory) -> [ChannelCandidate] {
        let framebuffers = inventory.framebuffers
        var assignment = [Int?](repeating: nil, count: inventory.proxies.count)
        var used = Set<Int>()

        for (proxyIndex, proxy) in inventory.proxies.enumerated() {
            guard let token = proxy.portToken else { continue }
            let sameToken = framebuffers.indices.filter { framebuffers[$0].portToken == token && !used.contains($0) }
            if let index = sameToken.first(where: { framebuffers[$0].hasDisplay }) ?? sameToken.first {
                assignment[proxyIndex] = index
                used.insert(index)
            }
        }

        for (proxyIndex, proxy) in inventory.proxies.enumerated() where assignment[proxyIndex] == nil {
            let preceding = framebuffers.indices
                .filter { framebuffers[$0].order < proxy.order && !used.contains($0) }
                .max { framebuffers[$0].order < framebuffers[$1].order }
            if let index = preceding {
                assignment[proxyIndex] = index
                used.insert(index)
                Log.debug(DDCService.logCategory, "Paired \(proxy.path) with \(framebuffers[index].path) by registry order")
            }
        }

        return inventory.proxies.enumerated().map { proxyIndex, proxy in
            let framebuffer = assignment[proxyIndex].map { framebuffers[$0] }
            let detail = "IOAVService \(proxy.path) ↔ " + (framebuffer.map { "framebuffer \($0.summary)" } ?? "no framebuffer")
            return ChannelCandidate(portID: proxy.path, transport: AVServiceTransport(service: proxy.service),
                                    framebuffer: framebuffer, order: proxy.order, detail: detail)
        }
    }

    /// The last path component naming a display pipe ("dispext0@A0000000" → "dispext0",
    /// "dispext0:dcpav-service-epic:0" → "dispext0", "disp0@…" → "disp0").
    static func portToken(in path: String) -> String? {
        for component in path.split(separator: "/").reversed() {
            for prefix in ["dispext", "disp"] where component.hasPrefix(prefix) {
                let rest = component.dropFirst(prefix.count)
                let digits = rest.prefix { $0.isASCII && $0.isNumber }
                guard !digits.isEmpty else { continue }
                let after = rest.dropFirst(digits.count)
                if after.isEmpty || after.first == "@" || after.first == ":" {
                    return prefix + digits
                }
            }
        }
        return nil
    }
}

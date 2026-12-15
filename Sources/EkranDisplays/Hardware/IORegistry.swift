import Foundation
import IOKit

/// Small, allocation-safe helpers around the IORegistry C API. All functions are thread-safe.
enum IORegistry {
    /// Runs `body` with the registry entry at `path` (e.g. CoreDisplay's "IODisplayLocation"); nil if absent.
    static func withEntry<T>(atPath path: String, _ body: (io_registry_entry_t) -> T) -> T? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        return body(entry)
    }

    static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func path(of entry: io_registry_entry_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        let result = buffer.withUnsafeMutableBufferPointer { pointer -> kern_return_t in
            guard let base = pointer.baseAddress else { return KERN_FAILURE }
            return IORegistryEntryGetPath(entry, kIOServicePlane, base)
        }
        guard result == KERN_SUCCESS else { return nil }
        return String(cString: buffer)
    }

    static func name(of entry: io_registry_entry_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let result = buffer.withUnsafeMutableBufferPointer { pointer -> kern_return_t in
            guard let base = pointer.baseAddress else { return KERN_FAILURE }
            return IORegistryEntryGetName(entry, base)
        }
        guard result == KERN_SUCCESS else { return nil }
        return String(cString: buffer)
    }

    /// Calls `body` for every service whose registry name is `name`. Returning false stops the iteration.
    static func forEachService(named name: String, _ body: (io_service_t) -> Bool) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching(name), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            let keepGoing = body(service)
            IOObjectRelease(service)
            if !keepGoing { break }
        }
    }

    /// Walks the whole service plane in registry order. Returning false stops the walk.
    static func walkServicePlane(_ body: (io_registry_entry_t) -> Bool) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS
        else { return }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
            let keepGoing = body(entry)
            IOObjectRelease(entry)
            if !keepGoing { break }
        }
    }
}

/// What the framebuffer behind a display exposes in the IORegistry (Apple Silicon: IOMobileFramebufferShim).
struct FramebufferInfo {
    let path: String
    /// "Transport" = {Upstream = DP; Downstream = HDMI} (e.g. the HDMI port of Apple Silicon Macs is DP→HDMI).
    let transportUpstream: String?
    let transportDownstream: String?
    /// EDID published directly on the framebuffer (rare on Apple Silicon, common on older systems).
    let edid: Data?
    /// DisplayAttributes.ProductAttributes (ManufacturerID, ProductName, AlphanumericSerialNumber, …).
    let productAttributes: [String: Any]
    /// DisplayAttributes (MaximumRefreshRate, MinimumVariableRefreshRate, SupportsVariableRefreshRate, …).
    let displayAttributes: [String: Any]

    static func read(path: String) -> FramebufferInfo? {
        IORegistry.withEntry(atPath: path) { entry in
            let transport = IORegistry.property(entry, "Transport") as? [String: Any]
            var edid: Data?
            for key in ["EDID", "IODisplayEDID", "IODisplayEDIDOriginal"] {
                if let data = IORegistry.property(entry, key) as? Data, EDIDParser.isValid(data) {
                    edid = data
                    break
                }
            }
            let attributes = IORegistry.property(entry, "DisplayAttributes") as? [String: Any] ?? [:]
            return FramebufferInfo(
                path: path,
                transportUpstream: Value.string(transport?["Upstream"]),
                transportDownstream: Value.string(transport?["Downstream"]),
                edid: edid,
                productAttributes: attributes["ProductAttributes"] as? [String: Any] ?? [:],
                displayAttributes: attributes
            )
        }
    }

    /// "dispext0" for ".../dispext0@A0000000/IOMobileFramebufferShim" (the DCP instance token shared with
    /// the display's DCPAVServiceProxy path ".../dispext0:dcpav-service-epic:0/DCPAVServiceProxy").
    static func instanceToken(forPath path: String) -> String? {
        for component in path.split(separator: "/").reversed() {
            let name = component.split(separator: "@", maxSplits: 1).first.map(String.init) ?? String(component)
            guard name.hasPrefix("disp") else { continue }
            let suffix = name.dropFirst(name.hasPrefix("dispext") ? 7 : 4)
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) { return name }
        }
        return nil
    }
}

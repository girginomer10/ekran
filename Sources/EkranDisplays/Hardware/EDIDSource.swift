import Foundation
import CoreGraphics
import IOKit
import IOKit.graphics
import EkranCore
import EkranPrivate

/// Locates the raw EDID of a display. Thread-safe (IOKit only); call off the main thread when possible.
enum EDIDSource {
    /// Tries, in order: CoreDisplay's "IODisplayEDID", the framebuffer's IORegistry properties
    /// (located through CoreDisplay's "IODisplayLocation"), the Apple Silicon DCP AV service paired with that
    /// framebuffer (IOAVServiceCopyEDID) and finally the Intel IODisplay info dictionary.
    static func read(displayID: DisplayID, coreDisplay: [String: Any]?) -> Data? {
        if let data = coreDisplay?["IODisplayEDID"] as? Data, EDIDParser.isValid(data) {
            return data
        }
        if let location = Value.string(coreDisplay?["IODisplayLocation"]) {
            if let data = FramebufferInfo.read(path: location)?.edid {
                return data
            }
            if let data = avServiceEDID(framebufferPath: location, builtIn: CGDisplayIsBuiltin(displayID) == 1) {
                return data
            }
        }
        return intelFramebufferEDID(displayID)
    }

    // MARK: Apple Silicon

    /// EDID via the DCPAVServiceProxy that belongs to the framebuffer at `framebufferPath`.
    /// Pairing: the shared "dispextN" path token, falling back to IORegistry order (a framebuffer's
    /// AV proxy is enumerated right after it).
    static func avServiceEDID(framebufferPath: String, builtIn: Bool) -> Data? {
        if let token = FramebufferInfo.instanceToken(forPath: framebufferPath) {
            var result: Data?
            var matched = false
            IORegistry.forEachService(named: "DCPAVServiceProxy") { service in
                guard let path = IORegistry.path(of: service), path.contains("/\(token):") else { return true }
                matched = true
                result = copyEDID(service)
                return false
            }
            if matched { return result }
        }
        // Registry-order fallback.
        var result: Data?
        var lastFramebufferPath: String?
        IORegistry.walkServicePlane { entry in
            let name = IORegistry.name(of: entry)
            if name == "IOMobileFramebufferShim" || name == "IOMobileFramebuffer" {
                lastFramebufferPath = IORegistry.path(of: entry)
            } else if name == "DCPAVServiceProxy", lastFramebufferPath == framebufferPath {
                let location = Value.string(IORegistry.property(entry, "Location"))
                let expected = builtIn ? "Embedded" : "External"
                if location == nil || location == expected {
                    result = copyEDID(entry)
                    return false
                }
            }
            return true
        }
        return result
    }

    private static func copyEDID(_ service: io_service_t) -> Data? {
        guard let avService = EKIOAVServiceCreateWithService(service),
              let edid = EKIOAVServiceCopyEDID(avService) else { return nil }
        let data = edid as Data
        return EDIDParser.isValid(data) ? data : nil
    }

    // MARK: Intel

    private static func intelFramebufferEDID(_ displayID: DisplayID) -> Data? {
        let port = EKCGDisplayIOServicePort(displayID)
        guard port != IO_OBJECT_NULL,
              let unmanaged = IODisplayCreateInfoDictionary(port, IOOptionBits(kIODisplayOnlyPreferredName))
        else { return nil }
        let info = unmanaged.takeRetainedValue() as NSDictionary
        guard let data = info[kIODisplayEDIDKey] as? Data, EDIDParser.isValid(data) else { return nil }
        return data
    }
}

import Foundation
import IOKit

/// IOReturn values used by the DDC transports. The IOKit macros defining them (iokit_common_err) are not
/// imported into Swift.
enum IOKitStatus {
    static let success: IOReturn = 0
    static let noDevice = IOReturn(bitPattern: 0xE000_02C0)
    static let badArgument = IOReturn(bitPattern: 0xE000_02C2)
    static let unsupported = IOReturn(bitPattern: 0xE000_02C7)
    static let unsupportedMode = IOReturn(bitPattern: 0xE000_02D2)

    static func describe(_ status: IOReturn) -> String {
        String(format: "0x%08X", UInt32(bitPattern: status))
    }
}

/// Small IORegistry helpers.
enum IORegistry {
    static func name(of entry: io_registry_entry_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 128) // io_name_t
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else { return nil }
        return buffer.withUnsafeBufferPointer { pointer in
            pointer.baseAddress.map { String(cString: $0) }
        }
    }

    /// Full service-plane path, e.g. "IOService:/AppleARMPE/arm-io@10F00000/…/IOMobileFramebufferShim".
    static func path(of entry: io_registry_entry_t) -> String? {
        if let path = IORegistryEntryCopyPath(entry, kIOServicePlane)?.takeRetainedValue() as String? {
            return path
        }
        var buffer = [CChar](repeating: 0, count: 512) // io_string_t
        guard IORegistryEntryGetPath(entry, kIOServicePlane, &buffer) == KERN_SUCCESS else { return nil }
        return buffer.withUnsafeBufferPointer { pointer in
            pointer.baseAddress.map { String(cString: $0) }
        }
    }

    static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Path without the "IOService:" plane prefix and trailing slashes, for comparisons.
    static func normalizedPath(_ path: String) -> String {
        var result = Substring(path)
        if let colon = result.firstIndex(of: ":"), result[..<colon] == "IOService" {
            result = result[result.index(after: colon)...]
        }
        while result.count > 1, result.hasSuffix("/") { result = result.dropLast() }
        return String(result)
    }
}

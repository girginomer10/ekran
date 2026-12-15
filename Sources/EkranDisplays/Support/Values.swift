import Foundation
import CoreGraphics

/// Tolerant accessors for values coming out of CoreDisplay / MonitorPanel / IOKit dictionaries
/// (NSNumber, CFBoolean, Bool, Int… depending on the source).
enum Value {
    static func bool(_ any: Any?) -> Bool {
        bool(any, default: false)
    }

    static func bool(_ any: Any?, default fallback: Bool) -> Bool {
        switch any {
        case let number as NSNumber: return number.boolValue
        case let flag as Bool: return flag
        case let integer as Int: return integer != 0
        default: return fallback
        }
    }

    static func int(_ any: Any?) -> Int? {
        switch any {
        case let number as NSNumber: return number.intValue
        case let integer as Int: return integer
        case let string as String: return Int(string)
        default: return nil
        }
    }

    static func double(_ any: Any?) -> Double? {
        switch any {
        case let number as NSNumber: return number.doubleValue
        case let double as Double: return double
        case let string as String: return Double(string)
        default: return nil
        }
    }

    static func string(_ any: Any?) -> String? {
        guard let string = any as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum Format {
    /// "60 Hz" or "59.95 Hz".
    static func hertz(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        let rounded = value.rounded()
        return abs(value - rounded) < 0.01 ? "\(Int(rounded)) Hz" : String(format: "%.2f Hz", value)
    }

    static func yesNo(_ value: Bool) -> String { value ? "Yes" : "No" }

    static func size(_ width: Int, _ height: Int) -> String { "\(width) × \(height)" }

    /// Human readable CGError, e.g. "CoreGraphics error 1001: illegal argument".
    static func cgError(_ error: CGError) -> String {
        let name: String
        switch error {
        case .success: name = "success"
        case .failure: name = "failure"
        case .illegalArgument: name = "illegal argument"
        case .invalidConnection: name = "invalid connection"
        case .invalidContext: name = "invalid context"
        case .cannotComplete: name = "cannot complete"
        case .notImplemented: name = "not implemented"
        case .rangeCheck: name = "range check"
        case .typeCheck: name = "type check"
        case .invalidOperation: name = "invalid operation"
        case .noneAvailable: name = "none available"
        @unknown default: name = "unknown"
        }
        return "CoreGraphics error \(error.rawValue): \(name)"
    }

    /// Decodes a PNP manufacturer ID (three 5-bit letters, 'A' = 1) as used by EDID bytes 8–9 and
    /// CGDisplayVendorNumber, e.g. 0x506C → "TCL", 0x0610 → "APP". Nil when the value is not a valid PNP ID.
    static func pnpID(_ value: UInt32) -> String? {
        guard value > 0, value <= 0x7FFF else { return nil }
        let letters = [(value >> 10) & 0x1F, (value >> 5) & 0x1F, value & 0x1F]
        guard letters.allSatisfy({ (1...26).contains($0) }) else { return nil }
        return String(String.UnicodeScalarView(letters.compactMap { UnicodeScalar($0 + 64) }))
    }
}

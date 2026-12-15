import Foundation
import EkranCore

/// Everything Ekran reads out of an EDID: the public `EDIDInfo` plus extra details for the information pane.
struct EDIDDetails {
    struct RangeLimits {
        var minVerticalHz: Int
        var maxVerticalHz: Int
        var minHorizontalKHz: Int
        var maxHorizontalKHz: Int
        var maxPixelClockMHz: Int?
    }

    struct HDRStaticMetadata {
        /// "SDR", "HDR (gamma)", "PQ / HDR10", "HLG".
        var transferFunctions: [String]
        /// cd/m².
        var maxLuminance: Double?
        var maxFrameAverageLuminance: Double?
        var minLuminance: Double?
    }

    var info: EDIDInfo
    /// Descriptor 0xFE (unspecified text, e.g. a laptop panel part number).
    var text: String?
    /// Descriptor 0xFD.
    var rangeLimits: RangeLimits?
    /// CTA-861 HDR static metadata data block.
    var hdr: HDRStaticMetadata?
    /// CTA-861 colorimetry / format flags (e.g. "YCbCr 4:4:4", "BT.2020 RGB").
    var colorFormats: [String] = []
    /// CTA-861 vendor-specific blocks (e.g. "HDMI 2.x", "AMD FreeSync").
    var features: [String] = []
    /// Tags of the extension blocks (0x02 = CTA-861, 0x70 = DisplayID, …).
    var extensionTags: [UInt8] = []

    var extensionSummary: String? {
        guard !extensionTags.isEmpty else { return nil }
        return extensionTags.map { tag -> String in
            switch tag {
            case 0x02: return "CTA-861"
            case 0x10: return "VTB"
            case 0x40: return "DI"
            case 0x50: return "LS"
            case 0x60: return "DPVL"
            case 0x70: return "DisplayID"
            case 0xF0: return "Block map"
            case 0xFF: return "Manufacturer"
            default: return String(format: "0x%02X", tag)
            }
        }.joined(separator: ", ")
    }
}

/// EDID 1.x parser (base block descriptors + CTA-861 extension data blocks).
enum EDIDParser {
    static let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    static func isValid(_ data: Data) -> Bool {
        data.count >= 128 && Array(data.prefix(8)) == header
    }

    static func parse(_ data: Data) -> EDIDDetails? {
        let bytes = [UInt8](data)
        guard bytes.count >= 128, Array(bytes[0..<8]) == header else { return nil }

        let manufacturerCode = UInt32(bytes[8]) << 8 | UInt32(bytes[9])
        let manufacturerID = Format.pnpID(manufacturerCode) ?? String(format: "%04X", manufacturerCode)
        let productCode = UInt16(bytes[10]) | UInt16(bytes[11]) << 8
        let serial = UInt32(bytes[12]) | UInt32(bytes[13]) << 8 | UInt32(bytes[14]) << 16 | UInt32(bytes[15]) << 24
        let week = Int(bytes[16])
        let year = Int(bytes[17]) + 1990
        let version = "\(bytes[18]).\(bytes[19])"
        let isDigital = bytes[20] & 0x80 != 0
        let gamma: Double? = bytes[23] == 0xFF ? nil : (Double(bytes[23]) + 100) / 100

        var monitorName: String?
        var monitorSerial: String?
        var text: String?
        var preferredTiming: String?
        var rangeLimits: EDIDDetails.RangeLimits?
        for offset in [54, 72, 90, 108] {
            let descriptor = Array(bytes[offset..<(offset + 18)])
            if descriptor[0] == 0, descriptor[1] == 0 {
                switch descriptor[3] {
                case 0xFC: monitorName = monitorName ?? descriptorText(descriptor[5...])
                case 0xFF: monitorSerial = monitorSerial ?? descriptorText(descriptor[5...])
                case 0xFE: text = text ?? descriptorText(descriptor[5...])
                case 0xFD: rangeLimits = rangeLimits ?? parseRangeLimits(descriptor)
                default: break
                }
            } else if preferredTiming == nil {
                preferredTiming = detailedTiming(descriptor)
            }
        }

        let extensionCount = Int(bytes[126])
        let info = EDIDInfo(
            manufacturerID: manufacturerID,
            productCode: productCode,
            serialNumber: serial,
            week: week,
            year: year,
            version: version,
            isDigital: isDigital,
            maxHorizontalSizeCM: Int(bytes[21]),
            maxVerticalSizeCM: Int(bytes[22]),
            gamma: gamma,
            monitorName: monitorName ?? text,
            monitorSerial: monitorSerial,
            preferredTiming: preferredTiming,
            extensionCount: extensionCount,
            raw: data
        )
        var details = EDIDDetails(info: info, text: text, rangeLimits: rangeLimits)
        parseExtensions(bytes, count: extensionCount, into: &details)
        return details
    }

    // MARK: Base block

    /// Descriptor text: ASCII up to the 0x0A terminator, without padding / control bytes.
    static func descriptorText(_ slice: ArraySlice<UInt8>) -> String? {
        var characters: [UInt8] = []
        for byte in slice {
            if byte == 0x0A { break }
            if byte >= 0x20, byte < 0x7F { characters.append(byte) }
        }
        let text = String(decoding: characters, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// "2560 × 1440 @ 59.95 Hz" from an 18-byte detailed timing descriptor.
    static func detailedTiming(_ d: [UInt8]) -> String? {
        guard d.count >= 18 else { return nil }
        let pixelClock = Int(d[0]) | Int(d[1]) << 8 // 10 kHz units
        let hActive = Int(d[2]) | Int(d[4] & 0xF0) << 4
        let hBlank = Int(d[3]) | Int(d[4] & 0x0F) << 8
        let vActive = Int(d[5]) | Int(d[7] & 0xF0) << 4
        let vBlank = Int(d[6]) | Int(d[7] & 0x0F) << 8
        let total = (hActive + hBlank) * (vActive + vBlank)
        guard pixelClock > 0, hActive > 0, vActive > 0, total > 0 else { return nil }
        let interlaced = d[17] & 0x80 != 0
        let refresh = Double(pixelClock) * 10_000 / Double(total)
        let height = interlaced ? vActive * 2 : vActive
        return "\(hActive) × \(height)\(interlaced ? "i" : "") @ \(Format.hertz(refresh))"
    }

    static func parseRangeLimits(_ d: [UInt8]) -> EDIDDetails.RangeLimits? {
        guard d.count >= 10 else { return nil }
        let flags = d[4]
        var minV = Int(d[5]), maxV = Int(d[6]), minH = Int(d[7]), maxH = Int(d[8])
        switch flags & 0x03 {
        case 0x03: minV += 255; maxV += 255
        case 0x02: maxV += 255
        default: break
        }
        switch flags & 0x0C {
        case 0x0C: minH += 255; maxH += 255
        case 0x08: maxH += 255
        default: break
        }
        guard maxV > 0 else { return nil }
        return EDIDDetails.RangeLimits(minVerticalHz: minV, maxVerticalHz: maxV, minHorizontalKHz: minH, maxHorizontalKHz: maxH,
                                       maxPixelClockMHz: d[9] > 0 ? Int(d[9]) * 10 : nil)
    }

    // MARK: Extensions

    private static func parseExtensions(_ bytes: [UInt8], count: Int, into details: inout EDIDDetails) {
        guard count > 0 else { return }
        for index in 1...count {
            let base = index * 128
            guard bytes.count >= base + 128 else { break }
            let tag = bytes[base]
            details.extensionTags.append(tag)
            if tag == 0x02 { parseCTA(Array(bytes[base..<(base + 128)]), into: &details) }
        }
    }

    private static func parseCTA(_ block: [UInt8], into details: inout EDIDDetails) {
        let revision = block[1]
        let dtdOffset = Int(block[2])
        if revision >= 2 {
            if block[3] & 0x20 != 0 { appendUnique("YCbCr 4:4:4", to: &details.colorFormats) }
            if block[3] & 0x10 != 0 { appendUnique("YCbCr 4:2:2", to: &details.colorFormats) }
        }
        // Data block collection: bytes 4 ..< dtdOffset (dtdOffset 0 = no data blocks / no DTDs).
        guard revision >= 3, dtdOffset > 4 else { return }
        let end = min(dtdOffset, 127)
        var position = 4
        while position < end {
            let header = block[position]
            let blockTag = header >> 5
            let length = Int(header & 0x1F)
            let start = position + 1
            let stop = min(start + length, end)
            guard start <= stop else { break }
            let payload = Array(block[start..<stop])
            switch blockTag {
            case 3: parseVendorBlock(payload, into: &details)
            case 7: parseExtendedBlock(payload, into: &details)
            default: break
            }
            position = start + length
        }
    }

    private static func parseVendorBlock(_ payload: [UInt8], into details: inout EDIDDetails) {
        guard payload.count >= 3 else { return }
        let oui = UInt32(payload[2]) << 16 | UInt32(payload[1]) << 8 | UInt32(payload[0])
        switch oui {
        case 0x000C03: appendUnique("HDMI 1.x", to: &details.features)
        case 0xC45DD8: appendUnique("HDMI 2.x", to: &details.features)
        case 0x00001A: appendUnique("AMD FreeSync", to: &details.features)
        case 0x90848B: appendUnique("HDR10+", to: &details.features)
        case 0x00D046: appendUnique("Dolby Vision", to: &details.features)
        default: break
        }
    }

    private static func parseExtendedBlock(_ payload: [UInt8], into details: inout EDIDDetails) {
        guard let extendedTag = payload.first else { return }
        switch extendedTag {
        case 0x01 where payload.count >= 4:
            // Vendor-specific video data block.
            let oui = UInt32(payload[3]) << 16 | UInt32(payload[2]) << 8 | UInt32(payload[1])
            if oui == 0x90848B { appendUnique("HDR10+", to: &details.features) }
            if oui == 0x00D046 { appendUnique("Dolby Vision", to: &details.features) }
        case 0x05 where payload.count >= 2:
            // Colorimetry data block.
            let flags = payload[1]
            if flags & 0x80 != 0 { appendUnique("BT.2020 RGB", to: &details.colorFormats) }
            if flags & 0x40 != 0 { appendUnique("BT.2020 YCC", to: &details.colorFormats) }
            if payload.count >= 3, payload[2] & 0x80 != 0 { appendUnique("DCI-P3", to: &details.colorFormats) }
        case 0x06 where payload.count >= 2:
            // HDR static metadata data block.
            let eotf = payload[1]
            var functions: [String] = []
            if eotf & 0x01 != 0 { functions.append("SDR") }
            if eotf & 0x02 != 0 { functions.append("HDR (gamma)") }
            if eotf & 0x04 != 0 { functions.append("PQ / HDR10") }
            if eotf & 0x08 != 0 { functions.append("HLG") }
            func luminance(_ code: UInt8) -> Double { 50 * pow(2, Double(code) / 32) }
            let maxLuminance = payload.count >= 4 && payload[3] > 0 ? luminance(payload[3]) : nil
            let maxAverage = payload.count >= 5 && payload[4] > 0 ? luminance(payload[4]) : nil
            var minLuminance: Double?
            if payload.count >= 6, let maxLuminance {
                minLuminance = maxLuminance * pow(Double(payload[5]) / 255, 2) / 100
            }
            details.hdr = EDIDDetails.HDRStaticMetadata(transferFunctions: functions, maxLuminance: maxLuminance,
                                                        maxFrameAverageLuminance: maxAverage, minLuminance: minLuminance)
        case 0x0E, 0x0F:
            appendUnique("YCbCr 4:2:0", to: &details.colorFormats)
        default:
            break
        }
    }

    private static func appendUnique(_ value: String, to list: inout [String]) {
        if !list.contains(value) { list.append(value) }
    }
}

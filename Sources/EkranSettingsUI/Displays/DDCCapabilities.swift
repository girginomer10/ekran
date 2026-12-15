import Foundation

/// Parsed MCCS capabilities string, e.g.
/// "(prot(monitor)type(LCD)model(XYZ)cmds(01 02 03)vcp(02 10 12 60(0F 11 12) D6(01 04))mccs_ver(2.2))".
struct DDCCapabilities: Equatable {
    var model: String?
    var type: String?
    var mccsVersion: String?
    /// VCP code → allowed values (empty for continuous controls).
    var codes: [UInt8: [UInt16]]

    var supportedCodes: Set<UInt8> { Set(codes.keys) }

    static func parse(_ string: String) -> DDCCapabilities {
        let bytes = Array(string.utf8)
        return DDCCapabilities(
            model: section("model", in: bytes).map(clean),
            type: section("type", in: bytes).map(clean),
            mccsVersion: section("mccs_ver", in: bytes).map(clean),
            codes: section("vcp", in: bytes).map(parseVCP) ?? [:]
        )
    }

    private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Contents of `name(...)` (balanced parentheses, case-insensitive name, not preceded by a letter).
    private static func section(_ name: String, in bytes: [UInt8]) -> String? {
        let needle = Array((name + "(").utf8)
        guard needle.count <= bytes.count else { return nil }
        var index = 0
        while index + needle.count <= bytes.count {
            let matches = zip(bytes[index..<(index + needle.count)], needle).allSatisfy { lowercase($0) == $1 }
            let precededByLetter = index > 0 && isLetter(bytes[index - 1])
            if matches && !precededByLetter {
                let start = index + needle.count
                var depth = 1
                var cursor = start
                while cursor < bytes.count {
                    if bytes[cursor] == UInt8(ascii: "(") {
                        depth += 1
                    } else if bytes[cursor] == UInt8(ascii: ")") {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    cursor += 1
                }
                return String(decoding: bytes[start..<min(cursor, bytes.count)], as: UTF8.self)
            }
            index += 1
        }
        return nil
    }

    private static func parseVCP(_ body: String) -> [UInt8: [UInt16]] {
        let bytes = Array(body.utf8)
        var result: [UInt8: [UInt16]] = [:]
        var lastCode: UInt8?
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if isHex(byte) {
                var end = index
                while end < bytes.count && isHex(bytes[end]) { end += 1 }
                for code in hexPairs(bytes[index..<end]) {
                    let value = UInt8(truncatingIfNeeded: code)
                    if result[value] == nil { result[value] = [] }
                    lastCode = value
                }
                index = end
            } else if byte == UInt8(ascii: "(") {
                var depth = 1
                var end = index + 1
                while end < bytes.count && depth > 0 {
                    if bytes[end] == UInt8(ascii: "(") { depth += 1 }
                    if bytes[end] == UInt8(ascii: ")") { depth -= 1 }
                    end += 1
                }
                let inner = bytes[(index + 1)..<max(index + 1, end - 1)]
                if let code = lastCode {
                    result[code] = topLevelValues(Array(inner))
                }
                index = end
            } else {
                index += 1
            }
        }
        return result
    }

    /// Hex values at nesting depth 0 of a value list ("0F 11 12" → [0x0F, 0x11, 0x12]).
    private static func topLevelValues(_ bytes: [UInt8]) -> [UInt16] {
        var values: [UInt16] = []
        var depth = 0
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "(") {
                depth += 1
                index += 1
            } else if byte == UInt8(ascii: ")") {
                depth = max(0, depth - 1)
                index += 1
            } else if depth == 0 && isHex(byte) {
                var end = index
                while end < bytes.count && isHex(bytes[end]) { end += 1 }
                values.append(contentsOf: hexPairs(bytes[index..<end]))
                index = end
            } else {
                index += 1
            }
        }
        return values
    }

    /// Splits a run of hex digits into two-digit values (some monitors omit the spaces).
    private static func hexPairs(_ digits: ArraySlice<UInt8>) -> [UInt16] {
        let text = String(decoding: digits, as: UTF8.self)
        guard text.count > 2 else { return UInt16(text, radix: 16).map { [$0] } ?? [] }
        var values: [UInt16] = []
        var current = text.startIndex
        while current < text.endIndex {
            let next = text.index(current, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
            if let value = UInt16(text[current..<next], radix: 16) { values.append(value) }
            current = next
        }
        return values
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == UInt8(ascii: "_")
    }

    private static func lowercase(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }
}

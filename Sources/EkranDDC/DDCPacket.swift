import Foundation

/// DDC/CI message framing and reply decoding (VESA DDC/CI 1.1 + MCCS).
///
/// Host → display messages go to the display's 7-bit I2C address 0x37 (8-bit write address 0x6E) and start
/// with the host source address 0x51. IOAVService takes the 0x51 as its "data address" argument, so a framed
/// message here starts at the length byte:
///
///     [0x80 | n, payload (n bytes)…, checksum]      checksum = 0x6E ^ 0x51 ^ XOR(all bytes before it)
///
/// The Intel IOI2C path sends the same frame with the 0x51 prepended (its checksum rule is identical).
/// Display → host replies start with the display source address 0x6E; their checksum is seeded with 0x50.
///
/// Note: some open-source tools seed the checksum of READ requests with 0x6E only. Many monitors (including
/// the TCL 27P2A this was verified on) silently ignore such requests, so every request is seeded with 0x6E ^ 0x51.
enum DDCPacket {
    /// 7-bit I2C address of the DDC/CI function of a display.
    static let displayAddress7Bit: UInt32 = 0x37
    /// 8-bit write address of the display (0x37 << 1).
    static let displayWriteAddress: UInt8 = 0x6E
    /// 8-bit read address of the display.
    static let displayReadAddress: UInt8 = 0x6F
    /// Source address of host-originated messages.
    static let hostSourceAddress: UInt8 = 0x51
    /// Checksum seed of display replies (virtual host address 0x50).
    static let replyChecksumSeed: UInt8 = 0x50

    enum Opcode {
        static let getVCP: UInt8 = 0x01
        static let getVCPReply: UInt8 = 0x02
        static let setVCP: UInt8 = 0x03
        static let capabilitiesRequest: UInt8 = 0xF3
        static let capabilitiesReply: UInt8 = 0xE3
    }

    /// Get VCP Feature reply: source, length, 8 payload bytes, checksum.
    static let vcpReplyLength = 11
    /// Largest capabilities fragment: source, length, opcode, 2 offset bytes, 32 data bytes, checksum.
    static let capabilitiesReplyLength = 38

    // MARK: Requests

    static func checksum<S: Sequence>(seed: UInt8, _ bytes: S) -> UInt8 where S.Element == UInt8 {
        bytes.reduce(seed, ^)
    }

    /// Frames a host → display message (without the leading 0x51 source byte).
    static func frame(_ payload: [UInt8]) -> [UInt8] {
        var message: [UInt8] = [0x80 | UInt8(truncatingIfNeeded: payload.count & 0x7F)]
        message.append(contentsOf: payload)
        message.append(checksum(seed: displayWriteAddress ^ hostSourceAddress, message))
        return message
    }

    /// [0x82, 0x01, vcp, chk]
    static func getVCPRequest(_ code: UInt8) -> [UInt8] {
        frame([Opcode.getVCP, code])
    }

    /// [0x84, 0x03, vcp, valueHigh, valueLow, chk]
    static func setVCPRequest(_ code: UInt8, value: UInt16) -> [UInt8] {
        frame([Opcode.setVCP, code, UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    /// [0x83, 0xF3, offsetHigh, offsetLow, chk]
    static func capabilitiesRequest(offset: UInt16) -> [UInt8] {
        frame([Opcode.capabilitiesRequest, UInt8(truncatingIfNeeded: offset >> 8), UInt8(truncatingIfNeeded: offset)])
    }

    // MARK: Replies

    /// Outcome of decoding a reply buffer.
    enum Reply<Value> {
        case value(Value)
        /// The display explicitly answered "unsupported VCP code".
        case unsupported
        /// A well-formed DDC/CI null message (display busy, or not able to answer this request).
        case nullMessage
        /// All-zero / all-0xFF buffer: nothing was received.
        case noAnswer
        /// Malformed message, checksum error or mismatched echo.
        case invalid(String)

        /// The buffer is a well-formed DDC/CI message sent by a display (used to find the right I2C bus).
        var isFromDisplay: Bool {
            switch self {
            case .value, .unsupported, .nullMessage: return true
            case .noAnswer, .invalid: return false
            }
        }
    }

    static func isSilence(_ raw: [UInt8]) -> Bool {
        raw.isEmpty || raw.allSatisfy { $0 == 0x00 } || raw.allSatisfy { $0 == 0xFF }
    }

    /// Makes index 0 the display source address. Some I2C drivers return the message without it.
    private static func normalized(_ raw: [UInt8]) -> [UInt8] {
        if let first = raw.first, first != displayWriteAddress, first & 0x80 != 0 {
            return [displayWriteAddress] + raw
        }
        return raw
    }

    /// Decodes the null message ([0x6E, 0x80, chk]) or reports the header problem.
    private static func decodeHeader<V>(_ r: [UInt8]) -> (length: Int, early: Reply<V>?) {
        guard r.count >= 3, r[0] == displayWriteAddress, r[1] & 0x80 != 0 else {
            return (0, .invalid("unexpected header \(hex(r.prefix(3)))"))
        }
        let length = Int(r[1] & 0x7F)
        if length == 0 {
            let valid = r[2] == checksum(seed: replyChecksumSeed, r[0..<2])
            return (0, valid ? .nullMessage : .invalid("null message with bad checksum"))
        }
        return (length, nil)
    }

    /// Get VCP Feature reply:
    /// [0]=0x6E [1]=0x88 [2]=0x02 [3]=result (0 ok, 1 unsupported) [4]=vcp [5]=type [6..7]=max [8..9]=current [10]=chk
    /// with chk == 0x50 ^ XOR(reply[0...9]).
    static func parseVCPReply(_ raw: [UInt8], code: UInt8) -> Reply<(current: UInt16, maximum: UInt16)> {
        if isSilence(raw) { return .noAnswer }
        let r = normalized(raw)
        let header: (length: Int, early: Reply<(current: UInt16, maximum: UInt16)>?) = decodeHeader(r)
        if let early = header.early { return early }
        guard header.length == 8, r.count >= vcpReplyLength else {
            return .invalid("unexpected reply length \(header.length): \(hex(r))")
        }
        guard r[10] == checksum(seed: replyChecksumSeed, r[0..<10]) else {
            return .invalid("checksum mismatch: \(hex(r))")
        }
        guard r[2] == Opcode.getVCPReply else {
            return .invalid(String(format: "unexpected opcode 0x%02X", r[2]))
        }
        switch r[3] {
        case 0x00: break
        case 0x01: return .unsupported
        default: return .invalid(String(format: "unexpected result code 0x%02X", r[3]))
        }
        guard r[4] == code else {
            return .invalid(String(format: "reply for VCP 0x%02X instead of 0x%02X", r[4], code))
        }
        let maximum = UInt16(r[6]) << 8 | UInt16(r[7])
        let current = UInt16(r[8]) << 8 | UInt16(r[9])
        return .value((current: current, maximum: maximum))
    }

    /// Capabilities reply fragment:
    /// [0]=0x6E [1]=0x80|len [2]=0xE3 [3..4]=offset echo, (len-3) data bytes, then chk (0x50 seed).
    /// An empty data array marks the end of the capabilities string.
    static func parseCapabilitiesReply(_ raw: [UInt8], offset: UInt16) -> Reply<[UInt8]> {
        if isSilence(raw) { return .noAnswer }
        let r = normalized(raw)
        let header: (length: Int, early: Reply<[UInt8]>?) = decodeHeader(r)
        if let early = header.early { return early }
        let length = header.length
        guard length >= 3, r.count >= length + 3 else {
            return .invalid("unexpected fragment length \(length): \(hex(r))")
        }
        guard r[length + 2] == checksum(seed: replyChecksumSeed, r[0..<(length + 2)]) else {
            return .invalid("fragment checksum mismatch: \(hex(r))")
        }
        guard r[2] == Opcode.capabilitiesReply else {
            return .invalid(String(format: "unexpected fragment opcode 0x%02X", r[2]))
        }
        let echoed = UInt16(r[3]) << 8 | UInt16(r[4])
        guard echoed == offset else {
            return .invalid("fragment offset \(echoed) instead of \(offset)")
        }
        return .value(Array(r[5..<(length + 2)]))
    }

    // MARK: Formatting

    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

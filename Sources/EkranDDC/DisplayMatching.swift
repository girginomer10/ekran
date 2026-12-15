import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

// MARK: - Display identity

/// Identity of an online display as reported by CoreDisplay (falling back to CoreGraphics).
struct DisplayIdentity {
    let id: DisplayID
    let name: String
    let vendor: UInt32
    let product: UInt32
    let serial: UInt32
    let week: Int?
    let year: Int?
    /// Image size in millimetres.
    let horizontalSizeMM: Double?
    let verticalSizeMM: Double?
    /// Every localized product name (for case-insensitive comparison with the framebuffer's ProductName).
    let productNames: [String]
    /// IORegistry path of the display's framebuffer.
    let ioLocation: String?

    var logLabel: String { "display \(id) (\(name))" }

    init(id: DisplayID, coreDisplayInfo info: [String: Any], fallbackName: String?) {
        func number(_ key: String) -> NSNumber? { info[key] as? NSNumber }
        self.id = id
        vendor = number("DisplayVendorID")?.uint32Value ?? CGDisplayVendorNumber(id)
        product = number("DisplayProductID")?.uint32Value ?? CGDisplayModelNumber(id)
        serial = number("DisplaySerialNumber")?.uint32Value ?? CGDisplaySerialNumber(id)
        week = number("DisplayWeekManufacture")?.intValue
        year = number("DisplayYearManufacture")?.intValue
        let physical = CGDisplayScreenSize(id)
        horizontalSizeMM = number("DisplayHorizontalImageSize")?.doubleValue ?? (physical.width > 0 ? Double(physical.width) : nil)
        verticalSizeMM = number("DisplayVerticalImageSize")?.doubleValue ?? (physical.height > 0 ? Double(physical.height) : nil)

        let localized = info["DisplayProductName"] as? [String: String] ?? [:]
        var names = Array(Set(localized.values.filter { !$0.isEmpty })).sorted()
        if let fallbackName, !fallbackName.isEmpty, !names.contains(fallbackName) { names.append(fallbackName) }
        productNames = names
        let preferred = localized["en_US"] ?? localized.values.sorted().first
        name = [preferred, fallbackName].compactMap { $0 }.first { !$0.isEmpty } ?? "Display \(id)"
        ioLocation = (info["IODisplayLocation"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 0 and 0xFFFFFFFF mean "no serial number" and never count as a match.
    static func isMeaningfulSerial(_ serial: UInt32?) -> Bool {
        guard let serial else { return false }
        return serial != 0 && serial != 0xFFFF_FFFF
    }
}

// MARK: - Candidate displays

struct DisplayClassification {
    /// Online external physical displays that may have a DDC channel.
    var candidates: [DisplayIdentity] = []
    /// Online displays that never get a DDC channel, with the reason.
    var excluded: [DisplayID: String] = [:]
}

enum DisplayCandidates {
    static func onlineDisplayIDs() -> [DisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func coreDisplayInfo(_ id: DisplayID) -> [String: Any] {
        guard let dictionary = EKCoreDisplayCopyInfoDictionary(id) else { return [:] }
        return (dictionary as NSDictionary) as? [String: Any] ?? [:]
    }

    /// Splits the online displays into DDC candidates and displays that never get a channel (built-in,
    /// virtual, AirPlay, Sidecar). Uses the ONLINE list so displays that mirror another one (e.g. HiDPI
    /// mirroring) keep their channel. MAIN THREAD: reads AppState and the virtual screen service.
    static func classify() -> DisplayClassification {
        let state = AppState.shared
        var infos: [DisplayID: DisplayInfo] = [:]
        for info in state.displays { infos[info.id] = info }
        let ownVirtual = Set(state.connectedVirtualScreens.values).union(state.hiDPIHelperIDs)

        var result = DisplayClassification()
        for id in onlineDisplayIDs() {
            let info = infos[id]
            let core = coreDisplayInfo(id)
            if let reason = exclusionReason(id: id, info: info, core: core, ownVirtual: ownVirtual) {
                result.excluded[id] = reason
            } else {
                result.candidates.append(DisplayIdentity(id: id, coreDisplayInfo: core, fallbackName: info?.name))
            }
        }
        return result
    }

    private static func exclusionReason(id: DisplayID, info: DisplayInfo?, core: [String: Any], ownVirtual: Set<DisplayID>) -> String? {
        if CGDisplayIsBuiltin(id) == 1 || info?.kind == .builtIn { return "built-in display" }
        if info?.kind == .sidecar || isSidecar(core) { return "Sidecar display" }
        if info?.kind == .airPlay || flag(core["kCGDisplayIsAirPlay"]) { return "AirPlay display" }
        if info?.kind == .virtual || info?.isOwnVirtual == true || ownVirtual.contains(id)
            || flag(core["kCGDisplayIsVirtualDevice"]) || CGDisplayVendorNumber(id) == EkranApp.virtualVendorID
            || Services.virtualScreens?.isOwnVirtualDisplay(id) == true {
            return "virtual display"
        }
        return nil
    }

    private static func isSidecar(_ core: [String: Any]) -> Bool {
        let names = (core["DisplayProductName"] as? [String: String])?.values ?? [:].values
        return names.contains { $0.range(of: "Sidecar", options: .caseInsensitive) != nil }
    }

    private static func flag(_ value: Any?) -> Bool {
        (value as? NSNumber)?.boolValue ?? (value as? Bool) ?? false
    }
}

// MARK: - Matching

/// A DDC channel assigned to a display.
struct ChannelMatch {
    let display: DisplayIdentity
    let candidate: ChannelCandidate
    /// Match score (IOAVService channels); nil when the channel was looked up directly for the display (Intel).
    let score: Int?
    let reasons: [String]

    /// Identifies the monitor on this physical path (capabilities cache key).
    var monitorIdentity: String {
        let monitor = candidate.framebuffer?.edidUUID
            ?? String(format: "%04X-%04X-%08X", display.vendor, display.product, display.serial)
        return "\(candidate.portID)|\(monitor)"
    }
}

/// Matches IOAVService channels to displays by score, greedily from the highest score down:
///   +10 CoreDisplay IODisplayLocation == framebuffer registry path
///   +1 for each EDID UUID segment that matches the display (vendor, product, manufacture date, image size)
///   +1 product name equal (case-insensitive), +1 serial number equal (0 / 0xFFFFFFFF ignored)
enum ChannelMatcher {
    static let minimumScore = 1

    static func score(_ framebuffer: FramebufferRecord, _ display: DisplayIdentity) -> (score: Int, reasons: [String]) {
        var score = 0
        var reasons: [String] = []
        func add(_ reason: String, _ points: Int = 1) {
            score += points
            reasons.append(reason)
        }

        if let location = display.ioLocation,
           IORegistry.normalizedPath(location) == IORegistry.normalizedPath(framebuffer.path) {
            add("IODisplayLocation", 10)
        }

        if let uuid = framebuffer.edidUUID {
            // e.g. "506C2010-0000-0000-1624-0103803C2178":
            //   0..3 vendor (big endian), 4..7 product (low byte, high byte), 19..22 week + (year - 1990),
            //   30..33 horizontal + vertical image size in cm.
            let characters = Array(uuid.uppercased())
            func segment(_ start: Int) -> String? {
                guard characters.count >= start + 4 else { return nil }
                return String(characters[start..<(start + 4)])
            }
            func matches(_ keys: [String], at start: Int) -> Bool {
                guard let value = segment(start) else { return false }
                return keys.contains { $0 != "0000" && $0 == value }
            }

            if matches([String(format: "%04X", display.vendor & 0xFFFF)], at: 0) { add("vendor") }
            let product = display.product & 0xFFFF
            if matches([String(format: "%02X%02X", product & 0xFF, product >> 8)], at: 4) { add("product") }
            if let week = display.week, let year = display.year,
               matches([String(format: "%02X%02X", byte(week), byte(year - 1990))], at: 19) {
                add("manufacture date")
            }
            if let width = display.horizontalSizeMM, let height = display.verticalSizeMM, width > 0, height > 0 {
                let keys = [FloatingPointRoundingRule.down, .toNearestOrAwayFromZero].map { rule in
                    String(format: "%02X%02X", byte(Int((width / 10).rounded(rule))), byte(Int((height / 10).rounded(rule))))
                }
                if matches(keys, at: 30) { add("image size") }
            }
        } else {
            // No EDID UUID: compare the framebuffer's product attributes directly.
            if let vendor = framebuffer.legacyManufacturerID, vendor != 0, vendor == display.vendor { add("vendor") }
            if let product = framebuffer.productID, product != 0, product == display.product { add("product") }
            if let week = framebuffer.week, let year = framebuffer.year, year > 0,
               week == display.week, year == display.year {
                add("manufacture date")
            }
        }

        if let name = framebuffer.productName,
           display.productNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            add("product name")
        }
        if DisplayIdentity.isMeaningfulSerial(framebuffer.serialNumber), framebuffer.serialNumber == display.serial {
            add("serial number")
        }
        return (score, reasons)
    }

    static func assign(_ candidates: [ChannelCandidate], to displays: [DisplayIdentity]) -> [ChannelMatch] {
        struct Scored {
            let candidate: Int
            let display: Int
            let score: Int
            let reasons: [String]
        }

        var scored: [Scored] = []
        for (candidateIndex, candidate) in candidates.enumerated() {
            guard let framebuffer = candidate.framebuffer else { continue }
            for (displayIndex, display) in displays.enumerated() {
                let result = score(framebuffer, display)
                Log.debug(DDCService.logCategory,
                          "Score \(result.score) [\(result.reasons.joined(separator: ", "))] for \(display.logLabel) ↔ \(candidate.portID)")
                if result.score >= minimumScore {
                    scored.append(Scored(candidate: candidateIndex, display: displayIndex, score: result.score, reasons: result.reasons))
                }
            }
        }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            let orderA = candidates[a.candidate].order, orderB = candidates[b.candidate].order
            if orderA != orderB { return orderA < orderB }
            return displays[a.display].id < displays[b.display].id
        }

        var usedCandidates = Set<Int>()
        var usedDisplays = Set<Int>()
        var matches: [ChannelMatch] = []
        for entry in scored where !usedCandidates.contains(entry.candidate) && !usedDisplays.contains(entry.display) {
            let ambiguous = scored.contains { other in
                guard other.score == entry.score else { return false }
                let rivalChannel = other.display == entry.display && other.candidate != entry.candidate
                    && !usedCandidates.contains(other.candidate)
                let rivalDisplay = other.candidate == entry.candidate && other.display != entry.display
                    && !usedDisplays.contains(other.display)
                return rivalChannel || rivalDisplay
            }
            usedCandidates.insert(entry.candidate)
            usedDisplays.insert(entry.display)
            if ambiguous {
                Log.warning(DDCService.logCategory,
                            "Ambiguous DDC match for \(displays[entry.display].logLabel): several channels share score \(entry.score)")
            }
            matches.append(ChannelMatch(display: displays[entry.display], candidate: candidates[entry.candidate],
                                        score: entry.score, reasons: entry.reasons + (ambiguous ? ["tie"] : [])))
        }
        return matches
    }

    private static func byte(_ value: Int) -> UInt32 {
        UInt32(max(0, min(255, value)))
    }
}

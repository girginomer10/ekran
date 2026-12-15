import Foundation
import EkranCore

/// Resolution parsing and the resolution ladder used by next/previous-resolution hotkeys and the CLI.
enum ModeTools {
    /// A resolution typed by the user: "1920x1080", "1920x1080@60", "1920x1080@59.94h", "1920×1080h@144".
    struct ResolutionRequest: Equatable {
        var width: Int
        var height: Int
        var refreshRate: Double?
        /// true = "h" suffix (HiDPI only); nil = not specified (non-HiDPI preferred, HiDPI accepted).
        var hiDPI: Bool?

        var label: String {
            var s = "\(width)×\(height)"
            if let r = refreshRate { s += " @ \(r.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(r)) : String(r)) Hz" }
            if hiDPI == true { s += " HiDPI" }
            return s
        }
    }

    /// A mode that can leave a physical display without a picture: hidden (private-API only) or not meant for the
    /// desktop. The display service applies these tentatively (Keep / Revert panel) unless the caller opts out, and
    /// configuration protection never re-applies them unattended (Ekran's own virtual screens are exempt from both).
    static func isRisky(_ mode: DisplayMode) -> Bool {
        mode.isHidden || !mode.isUsableForDesktopGUI
    }

    private static let resolutionPattern: NSRegularExpression = {
        // width x height, optional HiDPI flag, optional @refresh[hz], optional HiDPI flag.
        let pattern = #"^(\d{2,5})x(\d{2,5})(hidpi|h)?(?:@(\d{1,3}(?:\.\d{1,3})?)(?:hz)?)?(hidpi|h)?$"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    static func parseResolution(_ text: String) -> ResolutionRequest? {
        let s = text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "×", with: "x")
            .replacingOccurrences(of: "*", with: "x")
        let range = NSRange(s.startIndex..., in: s)
        guard let m = resolutionPattern.firstMatch(in: s, range: range) else { return nil }
        func group(_ i: Int) -> String? {
            guard let r = Range(m.range(at: i), in: s) else { return nil }
            return String(s[r])
        }
        guard let w = group(1).flatMap(Int.init), let h = group(2).flatMap(Int.init), w > 0, h > 0 else { return nil }
        let refresh = group(4).flatMap(Double.init)
        if let refresh, refresh <= 0 { return nil }
        let hiDPI: Bool? = (group(3) != nil || group(5) != nil) ? true : nil
        return ResolutionRequest(width: w, height: h, refreshRate: refresh, hiDPI: hiDPI)
    }

    /// Picks the mode for a typed resolution. Without "h" a non-HiDPI mode is preferred, falling back to HiDPI.
    /// Without a refresh rate the current refresh rate is kept when possible, otherwise the highest is used.
    static func bestMode(for request: ResolutionRequest, in modes: [DisplayMode], current: DisplayMode?) -> DisplayMode? {
        let sameSize = modes.filter { $0.width == request.width && $0.height == request.height }
        guard !sameSize.isEmpty else { return nil }
        var pool: [DisplayMode]
        if request.hiDPI == true {
            pool = sameSize.filter(\.isHiDPI)
        } else {
            let lowRes = sameSize.filter { !$0.isHiDPI }
            pool = lowRes.isEmpty ? sameSize : lowRes
        }
        let usable = pool.filter(\.isUsableForDesktopGUI)
        if !usable.isEmpty { pool = usable }
        // Prefer public (non-hidden) modes among equals.
        pool.sort { a, b in
            if a.isHidden != b.isHidden { return !a.isHidden }
            return a.refreshRate > b.refreshRate
        }
        guard !pool.isEmpty else { return nil }
        if let wanted = request.refreshRate {
            return pool
                .filter { $0.refreshRate <= 0 || abs($0.refreshRate - wanted) < 0.6 }
                .min { abs($0.refreshRate - wanted) < abs($1.refreshRate - wanted) }
        }
        if let current, current.refreshRate > 0,
           let same = pool.first(where: { abs($0.refreshRate - current.refreshRate) < 0.6 }) {
            return same
        }
        return pool.first
    }

    /// Refresh rates available for a size (for error messages).
    static func refreshRates(width: Int, height: Int, in modes: [DisplayMode]) -> [String] {
        let rates = Set(modes.filter { $0.width == width && $0.height == height && $0.refreshRate > 0 }
            .map { Int($0.refreshRate.rounded()) })
        return rates.sorted().map { "\($0) Hz" }
    }

    /// A few available sizes (for error messages), largest first.
    static func sampleSizes(_ modes: [DisplayMode], limit: Int = 8) -> String {
        var seen = Set<String>()
        var out: [String] = []
        for m in modes.sorted(by: { ($0.width, $0.height) > ($1.width, $1.height) }) {
            let key = "\(m.width)x\(m.height)\(m.isHiDPI ? "h" : "")"
            if seen.insert(key).inserted { out.append(key) }
            if out.count >= limit { break }
        }
        return out.joined(separator: ", ")
    }

    /// One mode per resolution with the same HiDPI-ness as `current`, usable for GUI, hidden modes only when
    /// allowed; the refresh rate closest to the current one is preferred. Sorted by width, then height.
    static func ladder(modes: [DisplayMode], current: DisplayMode, includeHidden: Bool) -> [DisplayMode] {
        let pool = modes.filter {
            $0.isHiDPI == current.isHiDPI && $0.isUsableForDesktopGUI && (includeHidden || !$0.isHidden)
        }
        func better(_ a: DisplayMode, than b: DisplayMode) -> Bool {
            let da = abs(a.refreshRate - current.refreshRate), db = abs(b.refreshRate - current.refreshRate)
            if abs(da - db) > 0.01 { return da < db }
            if a.isHidden != b.isHidden { return !a.isHidden }
            return a.refreshRate > b.refreshRate
        }
        var best: [String: DisplayMode] = [:]
        for mode in pool {
            let key = "\(mode.width)x\(mode.height)"
            if let existing = best[key] {
                if better(mode, than: existing) { best[key] = mode }
            } else {
                best[key] = mode
            }
        }
        // The current resolution is always the anchor of the ladder.
        best["\(current.width)x\(current.height)"] = current
        return best.values.sorted { ($0.width, $0.height) < ($1.width, $1.height) }
    }

    /// Next larger (direction > 0) or smaller resolution on the ladder; nil at the end of the ladder.
    static func step(from current: DisplayMode, direction: Int, modes: [DisplayMode], includeHidden: Bool) -> DisplayMode? {
        let list = ladder(modes: modes, current: current, includeHidden: includeHidden)
        let here = (current.width, current.height)
        if direction > 0 {
            return list.first { ($0.width, $0.height) > here }
        }
        return list.last { ($0.width, $0.height) < here }
    }
}

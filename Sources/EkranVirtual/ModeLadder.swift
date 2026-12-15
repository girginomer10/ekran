import Foundation
import CoreGraphics
import EkranCore

/// Pure resolution math for virtual screens and HiDPI helper screens (no side effects, no system calls).
enum ModeLadder {
    /// Largest framebuffer dimension (pixels) ever requested — the Metal texture limit on Apple Silicon.
    static let maxPixelDimension = 16384
    /// Smallest point dimension offered.
    static let minPointDimension = 200
    /// Upper bound of point resolutions offered by one screen (each may yield several pixel modes).
    static let resolutionLimit = 30
    /// Aspect-ratio tolerance when picking well-known resolutions for a user virtual screen.
    static let screenRatioTolerance = 0.015
    /// Tighter tolerance for HiDPI helpers: their image is scaled onto a physical panel, so the ratio must match
    /// (anything looser shows up as thin black bars or a visible stretch).
    static let helperRatioTolerance = 0.002

    /// A list of point resolutions plus the one to select when the screen connects.
    struct PointLadder: Equatable {
        /// Descending by area.
        var resolutions: [ResolutionSize]
        var preferred: ResolutionSize
    }

    // MARK: - Well-known resolutions

    /// Well-known resolutions (points, landscape). Portrait variants are derived by transposing.
    static let wellKnownLandscape: [ResolutionSize] = [
        // 16:9
        (7680, 4320), (6400, 3600), (6016, 3384), (5760, 3240), (5120, 2880), (4608, 2592), (4096, 2304),
        (3840, 2160), (3520, 1980), (3200, 1800), (3008, 1692), (2880, 1620), (2560, 1440), (2304, 1296),
        (2048, 1152), (1920, 1080), (1792, 1008), (1680, 945), (1600, 900), (1440, 810), (1366, 768),
        (1280, 720), (1152, 648), (1024, 576), (960, 540), (854, 480), (800, 450), (640, 360),
        // 16:10
        (5120, 3200), (3840, 2400), (3456, 2160), (3360, 2100), (3200, 2000), (3072, 1920), (3024, 1890),
        (2880, 1800), (2560, 1600), (2304, 1440), (2048, 1280), (1920, 1200), (1728, 1080), (1680, 1050),
        (1512, 945), (1440, 900), (1344, 840), (1280, 800), (1152, 720), (1024, 640), (960, 600), (800, 500),
        (640, 400),
        // 17:9 (DCI)
        (8192, 4320), (4096, 2160), (2048, 1080),
        // 2:1
        (3840, 1920), (2880, 1440), (2560, 1280), (2160, 1080), (1920, 960), (1440, 720),
        // "21:9" ultrawide family (64:27, 43:18, 12:5, 7:3)
        (6880, 2880), (5120, 2160), (3840, 1600), (3440, 1440), (3360, 1440), (2880, 1200), (2752, 1152),
        (2580, 1080), (2560, 1080), (2520, 1080), (2304, 960), (2064, 864), (1920, 800), (1720, 720), (1680, 720),
        // 32:9 super ultrawide
        (7680, 2160), (6400, 1800), (5120, 1440), (3840, 1080), (3200, 900), (2560, 720), (1920, 540),
        // 3:2
        (3240, 2160), (3000, 2000), (2880, 1920), (2736, 1824), (2496, 1664), (2256, 1504), (2160, 1440),
        (1920, 1280), (1800, 1200), (1680, 1120), (1500, 1000), (1440, 960), (1152, 768), (960, 640), (720, 480),
        // 4:3
        (4096, 3072), (3200, 2400), (2880, 2160), (2732, 2048), (2560, 1920), (2304, 1728), (2048, 1536),
        (1920, 1440), (1600, 1200), (1440, 1080), (1400, 1050), (1280, 960), (1152, 864), (1024, 768),
        (960, 720), (800, 600), (640, 480),
        // 5:4
        (2560, 2048), (2000, 1600), (1800, 1440), (1600, 1280), (1280, 1024), (1000, 800), (960, 768), (800, 640),
        // 1:1
        (4096, 4096), (2048, 2048), (1920, 1920), (1600, 1600), (1440, 1440), (1200, 1200), (1080, 1080),
        (1024, 1024), (960, 960), (800, 800), (720, 720),
    ].map { ResolutionSize(width: $0.0, height: $0.1) }

    /// Well-known resolutions in both orientations.
    static let wellKnown: [ResolutionSize] = {
        var seen = Set<ResolutionSize>()
        var result: [ResolutionSize] = []
        for size in wellKnownLandscape {
            for candidate in [size, ResolutionSize(width: size.height, height: size.width)] where seen.insert(candidate).inserted {
                result.append(candidate)
            }
        }
        return result
    }()

    // MARK: - Ladders

    /// Point resolutions of a user virtual screen: max, default and custom resolutions, plus (when
    /// `generateModeLadder`) a ladder in the screen's aspect ratio from max down to about a third of max.
    /// Everything is ≤ max and ≤ `pointLimit`; at most `resolutionLimit` entries.
    static func ladder(for config: VirtualScreenConfig, pointLimit: Int) -> PointLadder {
        let limit = max(minPointDimension, pointLimit)
        let maxSize = ResolutionSize(width: config.maxWidth.clamped(to: minPointDimension...limit),
                                     height: config.maxHeight.clamped(to: minPointDimension...limit))

        var preferred = maxSize
        if let w = config.defaultWidth, let h = config.defaultHeight,
           w >= minPointDimension, h >= minPointDimension, w <= maxSize.width, h <= maxSize.height {
            preferred = ResolutionSize(width: w, height: h)
        }

        let custom = config.customResolutions.filter {
            $0.width >= minPointDimension && $0.height >= minPointDimension
                && $0.width <= maxSize.width && $0.height <= maxSize.height
        }

        var optional: [ResolutionSize] = []
        if config.generateModeLadder {
            let maxRatio = ratio(maxSize)
            let aspectRatio = (config.aspectWidth > 0 && config.aspectHeight > 0)
                ? Double(config.aspectWidth) / Double(config.aspectHeight) : maxRatio
            // Marketing ratios ("21:9") rarely match the real pixel ratio (3440x1440 = 43:18): when max is close
            // to the nominal ratio, follow max exactly so the whole ladder scales cleanly.
            let useMaxRatio = abs(maxRatio - aspectRatio) / aspectRatio <= 0.06
            let target = useMaxRatio ? maxRatio : aspectRatio
            let base = useMaxRatio ? maxSize : fit(ratio: target, in: maxSize)
            let minWidth = Double(base.width) / 3 * 0.97
            let minHeight = Double(base.height) / 3 * 0.97

            let known = wellKnown.filter {
                $0.width <= maxSize.width && $0.height <= maxSize.height
                    && Double($0.width) >= minWidth && Double($0.height) >= minHeight
                    && matches($0, ratio: target, tolerance: screenRatioTolerance)
            }
            optional.append(base)
            optional.append(contentsOf: known)

            // Unusual ratio: few well-known matches — fill the ladder with computed even-numbered steps.
            if known.filter({ $0 != base && $0 != maxSize }).count < 6 {
                for factor in [0.9, 0.8, 0.75, 2.0 / 3.0, 0.6, 0.5, 0.4, 1.0 / 3.0] {
                    let step = scaled(base, by: factor)
                    if step.width >= minPointDimension, step.height >= minPointDimension { optional.append(step) }
                }
            }
        }

        let mandatory = unique([maxSize, preferred] + custom)
        let resolutions = capped(mandatory: mandatory, optional: optional, limit: resolutionLimit)
        return PointLadder(resolutions: resolutions, preferred: preferred)
    }

    /// "Looks like" ladder of a HiDPI helper for a panel with `native` pixels: native, ~90%, 80%, 75%, 2/3, 60%
    /// and 50%, plus well-known resolutions of exactly that aspect ratio (all even), plus `target`.
    static func helperLadder(native: ResolutionSize, target: ResolutionSize, pointLimit: Int) -> [ResolutionSize] {
        let limit = max(minPointDimension, pointLimit)
        let nativeSize = ResolutionSize(width: min(native.width, limit), height: min(native.height, limit))
        let nativeRatio = ratio(nativeSize)

        var optional: [ResolutionSize] = []
        for factor in [0.9, 0.8, 0.75, 2.0 / 3.0, 0.6, 0.5] {
            optional.append(scaled(nativeSize, by: factor))
        }
        let minWidth = Double(nativeSize.width) * 0.5 * 0.99
        let minHeight = Double(nativeSize.height) * 0.5 * 0.99
        optional.append(contentsOf: wellKnown.filter {
            $0.width <= nativeSize.width && $0.height <= nativeSize.height
                && Double($0.width) >= minWidth && Double($0.height) >= minHeight
                && $0.width % 2 == 0 && $0.height % 2 == 0
                && matches($0, ratio: nativeRatio, tolerance: helperRatioTolerance)
        })

        let mandatory = unique([nativeSize, target]).filter {
            $0.width >= minPointDimension && $0.height >= minPointDimension && $0.width <= limit && $0.height <= limit
        }
        let filteredOptional = optional.filter { $0.width >= minPointDimension && $0.height >= minPointDimension }
        return capped(mandatory: mandatory, optional: filteredOptional, limit: resolutionLimit)
    }

    // MARK: - Pixel modes

    /// Pixel sizes for a ladder. HiDPI screens get (2w, 2h) for every point resolution — macOS then offers
    /// "looks like w×h" — and, with `includeLowResolution`, (w, h) as well so 1x variants exist.
    /// The preferred resolution's pixel size comes first, the rest follow in descending order.
    static func pixelSizes(for ladder: PointLadder, hiDPI: Bool, includeLowResolution: Bool) -> [ResolutionSize] {
        var sizes: [ResolutionSize] = []
        func add(_ size: ResolutionSize) {
            guard size.width > 0, size.height > 0,
                  size.width <= maxPixelDimension, size.height <= maxPixelDimension,
                  !sizes.contains(size) else { return }
            sizes.append(size)
        }
        add(hiDPI ? doubled(ladder.preferred) : ladder.preferred)
        for point in ladder.resolutions {
            if hiDPI {
                add(doubled(point))
                if includeLowResolution { add(point) }
            } else {
                add(point)
            }
        }
        // Make sure the preferred resolution is reachable even if its 2x size exceeded the limit.
        if sizes.isEmpty { add(ladder.preferred) }
        guard let first = sizes.first else { return [] }
        return [first] + sortedDescending(Array(sizes.dropFirst()))
    }

    /// Refresh rates offered: the configured rate, plus 60 Hz when it is higher than 60.
    static func refreshRates(for configured: Double) -> [Double] {
        let rate = configured > 0 ? min(max(configured, 1), 500) : 60
        var rates = [rate]
        if abs(rate - 60) > 0.5 && rate > 60 { rates.append(60) }
        return rates
    }

    /// Physical size for a diagonal and aspect ratio: w = d·aw/√(aw²+ah²), h = d·ah/√(aw²+ah²).
    static func physicalSize(diagonalInches: Double, aspectWidth: Int, aspectHeight: Int) -> CGSize {
        let inches = diagonalInches > 0 ? min(max(diagonalInches, 1), 1000) : 27
        let diagonal = inches * 25.4
        let aw = Double(max(1, aspectWidth))
        let ah = Double(max(1, aspectHeight))
        let hypot = (aw * aw + ah * ah).squareRoot()
        return CGSize(width: diagonal * aw / hypot, height: diagonal * ah / hypot)
    }

    // MARK: - Helpers

    static func doubled(_ size: ResolutionSize) -> ResolutionSize {
        ResolutionSize(width: size.width * 2, height: size.height * 2)
    }

    static func ratio(_ size: ResolutionSize) -> Double {
        size.height > 0 ? Double(size.width) / Double(size.height) : 0
    }

    static func matches(_ size: ResolutionSize, ratio target: Double, tolerance: Double) -> Bool {
        guard target > 0, size.height > 0 else { return false }
        return abs(ratio(size) - target) / target <= tolerance
    }

    /// Nearest even integer (at least 2).
    static func evenRound(_ value: Double) -> Int {
        max(2, Int((value / 2).rounded()) * 2)
    }

    /// `base` scaled by `factor`, both dimensions even, height derived from the width to keep the ratio.
    static func scaled(_ base: ResolutionSize, by factor: Double) -> ResolutionSize {
        let width = evenRound(Double(base.width) * factor)
        let height = evenRound(Double(width) * Double(base.height) / Double(max(1, base.width)))
        return ResolutionSize(width: width, height: height)
    }

    /// Largest even-sized resolution with ratio `target` that fits inside `bounds`.
    static func fit(ratio target: Double, in bounds: ResolutionSize) -> ResolutionSize {
        guard target > 0 else { return bounds }
        if ratio(bounds) > target {
            // Bounds are wider than the target: height limited.
            let width = min(bounds.width, evenRound(Double(bounds.height) * target))
            return ResolutionSize(width: width, height: bounds.height)
        }
        let height = min(bounds.height, evenRound(Double(bounds.width) / target))
        return ResolutionSize(width: bounds.width, height: height)
    }

    static func unique(_ list: [ResolutionSize]) -> [ResolutionSize] {
        var seen = Set<ResolutionSize>()
        return list.filter { seen.insert($0).inserted }
    }

    /// Descending by area, then width.
    static func sortedDescending(_ list: [ResolutionSize]) -> [ResolutionSize] {
        list.sorted { a, b in
            let areaA = a.width * a.height, areaB = b.width * b.height
            return areaA != areaB ? areaA > areaB : a.width > b.width
        }
    }

    /// Keeps `mandatory` (in priority order) and fills the remaining slots up to `limit` with evenly spaced
    /// entries of `optional`, so a long ladder keeps its full range. Result is sorted descending.
    static func capped(mandatory: [ResolutionSize], optional: [ResolutionSize], limit: Int) -> [ResolutionSize] {
        let must = Array(unique(mandatory).prefix(limit))
        let mustSet = Set(must)
        let rest = sortedDescending(unique(optional).filter { !mustSet.contains($0) })
        let slots = limit - must.count
        guard slots > 0, !rest.isEmpty else { return sortedDescending(must) }
        if rest.count <= slots { return sortedDescending(must + rest) }
        var picked: [ResolutionSize] = []
        if slots == 1 {
            picked = [rest[0]]
        } else {
            var used = Set<Int>()
            for i in 0..<slots {
                let index = Int((Double(i) * Double(rest.count - 1) / Double(slots - 1)).rounded())
                if used.insert(index).inserted { picked.append(rest[index]) }
            }
        }
        return sortedDescending(must + picked)
    }

    static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a), y = abs(b)
        while y != 0 { (x, y) = (y, x % y) }
        return max(1, x)
    }
}

/// Stable (process-independent) hashing. Swift's `hashValue` is randomized per launch, so it must never be used
/// for identities that macOS remembers (display serial / product IDs).
enum StableHash {
    static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    static func fnv1a32(_ string: String) -> UInt32 {
        var hash: UInt32 = 0x811C_9DC5
        for byte in string.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        return hash
    }

    /// 16-bit product ID derived from a config ID (never 0 or 0xFFFF).
    static func productID(for id: UUID) -> UInt32 {
        let hash = fnv1a32("ekran.product." + id.uuidString)
        let folded = (hash >> 16) ^ (hash & 0xFFFF)
        return (folded == 0 || folded == 0xFFFF) ? 0x0E4A : folded
    }

    /// Deterministic UUID derived from a string (RFC 4122 variant bits set).
    static func uuid(from string: String) -> UUID {
        let a = fnv1a64(string)
        let b = fnv1a64("ekran.uuid." + string)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * UInt64(i)))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * UInt64(i)))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Serial number seed for the HiDPI helper of a physical display (never 0).
    static func helperSerial(for key: DisplayKey) -> UInt32 {
        let hash = fnv1a32("ekran.hidpi-helper." + key.rawValue)
        return hash == 0 ? 0x0E4A_0001 : hash
    }
}

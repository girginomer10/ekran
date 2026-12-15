import Foundation
import CoreGraphics
import EkranCore
import EkranPrivate

/// Everything needed to create one CGVirtualDisplay: descriptor values and the mode list.
struct VirtualDisplayPlan {
    var name: String
    var vendorID: UInt32
    var productID: UInt32
    var serialNumber: UInt32
    /// Point resolutions offered (descending).
    var points: [ResolutionSize]
    /// Point resolution selected after connecting.
    var preferred: ResolutionSize
    var hiDPI: Bool
    /// First entry is the configured rate.
    var refreshRates: [Double]
    /// Pixel sizes handed to CGVirtualDisplay (preferred first).
    var pixelSizes: [ResolutionSize]
    var maxPixels: ResolutionSize
    var sizeInMillimeters: CGSize

    var refreshRate: Double { refreshRates.first ?? 60 }

    /// Whether the preferred resolution exists as a 2x HiDPI mode.
    var preferredIsHiDPI: Bool {
        hiDPI && pixelSizes.contains(ModeLadder.doubled(preferred))
    }

    /// The mode to select once the display is online.
    var preferredSpec: DisplayModeSpec {
        DisplayModeSpec(width: preferred.width, height: preferred.height, hiDPI: preferredIsHiDPI, refreshRate: refreshRate)
    }

    /// Mode specs for EKVirtualDisplayApplyModes (PIXELS), optionally restricted to other refresh rates.
    func modeSpecs(refreshRates override: [Double]? = nil) -> [EKVirtualDisplayModeSpec] {
        let rates = override ?? refreshRates
        var specs: [EKVirtualDisplayModeSpec] = []
        specs.reserveCapacity(pixelSizes.count * rates.count)
        for size in pixelSizes {
            for rate in rates {
                specs.append(EKVirtualDisplayModeSpec(width: UInt32(size.width), height: UInt32(size.height), refreshRate: rate))
            }
        }
        return specs
    }

    /// Short description for logs.
    var summary: String {
        let rates = refreshRates.map { String(format: "%.0f", $0) }.joined(separator: "/")
        return "\(points.count) resolutions, \(pixelSizes.count) pixel modes @ \(rates) Hz, max \(maxPixels.width)x\(maxPixels.height) px, "
            + "preferred \(preferred.width)x\(preferred.height)\(preferredIsHiDPI ? " HiDPI" : ""), "
            + String(format: "%.0fx%.0f mm", sizeInMillimeters.width, sizeInMillimeters.height)
    }

    /// Builds a plan for `config` using an explicit point ladder.
    /// - Parameter includeLowResolution: for HiDPI screens also offer the 1x (w, h) pixel modes.
    /// - Parameter sizeInMillimeters: overrides the size derived from the config's diagonal and aspect.
    static func make(config: VirtualScreenConfig, ladder: ModeLadder.PointLadder, includeLowResolution: Bool,
                     sizeInMillimeters: CGSize? = nil) -> VirtualDisplayPlan {
        let pixelSizes = ModeLadder.pixelSizes(for: ladder, hiDPI: config.hiDPI, includeLowResolution: includeLowResolution)
        let maxPixels = ResolutionSize(width: pixelSizes.map(\.width).max() ?? ladder.preferred.width,
                                       height: pixelSizes.map(\.height).max() ?? ladder.preferred.height)

        var aspectWidth = config.aspectWidth
        var aspectHeight = config.aspectHeight
        if aspectWidth <= 0 || aspectHeight <= 0 {
            let reference = ladder.resolutions.first ?? ladder.preferred
            let divisor = ModeLadder.gcd(reference.width, reference.height)
            aspectWidth = reference.width / divisor
            aspectHeight = reference.height / divisor
        }
        let size = sizeInMillimeters ?? ModeLadder.physicalSize(diagonalInches: config.diagonalInches,
                                                                aspectWidth: aspectWidth, aspectHeight: aspectHeight)

        let trimmed = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return VirtualDisplayPlan(
            name: trimmed.isEmpty ? "Virtual Screen" : trimmed,
            vendorID: EkranApp.virtualVendorID,
            productID: StableHash.productID(for: config.id),
            serialNumber: config.serialNumber == 0 ? 1 : config.serialNumber,
            points: ladder.resolutions,
            preferred: ladder.preferred,
            hiDPI: config.hiDPI,
            refreshRates: ModeLadder.refreshRates(for: config.refreshRate),
            pixelSizes: pixelSizes,
            maxPixels: maxPixels,
            sizeInMillimeters: size
        )
    }

    /// Point ladder of a user virtual screen. The single source for both the display `connect` creates
    /// (`make(for:)`) and the editor preview (`VirtualScreenServicing.plannedResolutions(for:)`).
    static func pointLadder(for config: VirtualScreenConfig) -> ModeLadder.PointLadder {
        let pointLimit = config.hiDPI ? ModeLadder.maxPixelDimension / 2 : ModeLadder.maxPixelDimension
        return ModeLadder.ladder(for: config, pointLimit: pointLimit)
    }

    /// Plan of a user virtual screen (ladder generated from the config).
    static func make(for config: VirtualScreenConfig) -> VirtualDisplayPlan {
        make(config: config, ladder: pointLadder(for: config), includeLowResolution: config.hiDPI)
    }
}

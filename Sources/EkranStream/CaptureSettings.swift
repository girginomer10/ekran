import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// Everything that goes into an SCStreamConfiguration. Comparing two values tells whether a running
/// stream needs `updateConfiguration`.
struct CaptureSettings: Equatable {
    /// Output size in pixels.
    var width: Int
    var height: Int
    /// Captured region in points of the display or window (origin top-left); nil = all of it.
    var sourceRect: CGRect?
    var frameRate: Int
    var showsCursor: Bool
    /// Sample the display or window at its full backing resolution.
    var bestResolution: Bool

    /// Generous upper bound for one output dimension.
    static let maxDimension: CGFloat = 16384
    static let minDimension = 16

    /// Rounds a size to whole, even pixel dimensions inside the supported range (keeps the aspect ratio).
    static func outputSize(for size: CGSize) -> (width: Int, height: Int) {
        var w = size.width.isFinite ? size.width : 0
        var h = size.height.isFinite ? size.height : 0
        let longest = max(w, h)
        if longest > maxDimension {
            let factor = maxDimension / longest
            w *= factor
            h *= factor
        }
        var iw = max(minDimension, Int(w.rounded()))
        var ih = max(minDimension, Int(h.rounded()))
        iw += iw % 2
        ih += ih % 2
        return (iw, ih)
    }

    func makeConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        if let sourceRect { config.sourceRect = sourceRect }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate)))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = showsCursor
        config.queueDepth = 5
        config.colorSpaceName = CGColorSpace.displayP3
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.captureResolution = bestResolution ? .best : .automatic
        config.backgroundColor = CGColor.black
        // Single-window captures (no effect on display filters): just the window — no shadow margin, so the picture
        // has the window's exact aspect ratio — and all of it, even while it is partly off screen.
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.streamName = "Ekran"
        return config
    }
}

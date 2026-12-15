import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import QuartzCore
import ScreenCaptureKit
import EkranCore

/// Hands the newest captured frame from the capture queue to a layer on the main thread.
///
/// Frames that arrive while the main thread is busy replace each other, so a slow main thread never
/// builds a backlog. At most two capture buffers are held (the pending one and the one on screen),
/// which keeps ScreenCaptureKit's buffer pool (queueDepth 5) from running dry.
final class FrameRelay {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var pendingSurface: IOSurfaceRef?
    private var pendingBuffer: CVPixelBuffer?
    private var drainScheduled = false
    private var framesSinceSample = 0
    private var detached = false

    // Main-thread state.
    private weak var layer: CALayer?
    private var displayedBuffer: CVPixelBuffer?
    private var deliveredFirstFrame = false
    /// Called on the main thread when the first frame reaches the layer.
    var onFirstFrame: (() -> Void)?

    /// Main thread.
    func attach(to layer: CALayer) {
        self.layer = layer
    }

    /// Main thread. Stops delivery; the layer keeps showing the last frame.
    func detach() {
        layer = nil
        onFirstFrame = nil
        displayedBuffer = nil
        lock.lock()
        detached = true
        pendingSurface = nil
        pendingBuffer = nil
        lock.unlock()
    }

    /// Capture queue.
    func push(surface: IOSurfaceRef, buffer: CVPixelBuffer) {
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        pendingSurface = surface
        pendingBuffer = buffer
        framesSinceSample += 1
        let needsDrain = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if needsDrain {
            DispatchQueue.main.async { [weak self] in self?.drain() }
        }
    }

    /// Complete frames received since the previous call (any thread).
    func takeFrameCount() -> Int {
        lock.lock()
        let count = framesSinceSample
        framesSinceSample = 0
        lock.unlock()
        return count
    }

    private func drain() {
        lock.lock()
        let surface = pendingSurface
        let buffer = pendingBuffer
        pendingSurface = nil
        pendingBuffer = nil
        drainScheduled = false
        lock.unlock()
        guard let surface, let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit()
        // Keep the buffer alive while its surface is on screen so the pool does not recycle it early.
        displayedBuffer = buffer
        if !deliveredFirstFrame {
            deliveredFirstFrame = true
            onFirstFrame?()
        }
    }
}

/// Owns exactly one SCStream for its whole lifetime (a restart creates a new engine), so callbacks of
/// an old stream can never reach a newer one. Control methods are main-thread only; frames arrive on a
/// private serial queue.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    let relay = FrameRelay()
    /// Main thread: the running stream stopped because of an error.
    var onStop: ((Error) -> Void)?
    private(set) var isShutDown = false

    private let sampleQueue: DispatchQueue
    private var stream: SCStream?

    private static let displayP3PropertyList: CFPropertyList? = CGColorSpace(name: CGColorSpace.displayP3)?.copyPropertyList()

    init(label: String) {
        sampleQueue = DispatchQueue(label: "app.ekran.stream.frames.\(label)", qos: .userInteractive)
        super.init()
    }

    /// Creates and starts the stream. `completion` runs on the main thread; a CancellationError means the
    /// engine was shut down while starting.
    func start(filter: SCContentFilter, configuration: SCStreamConfiguration, completion: @escaping (Error?) -> Void) {
        guard !isShutDown, stream == nil else {
            completion(CancellationError())
            return
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        } catch {
            completion(error)
            return
        }
        self.stream = stream
        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.isShutDown, self.stream === stream else {
                    // Shut down (or released) while starting: make sure the stream does not keep running.
                    if error == nil { stream.stopCapture(completionHandler: nil) }
                    completion(error ?? CancellationError())
                    return
                }
                if error != nil { self.stream = nil }
                completion(error)
            }
        }
    }

    /// Applies new settings to the running stream. `completion` runs on the main thread.
    func update(configuration: SCStreamConfiguration, completion: @escaping (Error?) -> Void) {
        guard !isShutDown, let stream else {
            completion(CancellationError())
            return
        }
        stream.updateConfiguration(configuration) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    /// Stops capturing and detaches every handler. Idempotent.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        onStop = nil
        relay.detach()
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { error in
            if let error {
                Log.debug(StreamLog.category, "Stopping capture reported: \(StreamError.logDescription(error))")
            }
            // Keeps the stream alive until it has fully stopped.
            withExtendedLifetime(stream) {}
        }
    }

    // MARK: SCStreamOutput (capture queue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[SCStreamFrameInfo.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }
        Self.tagColorSpaceIfNeeded(surface)
        relay.push(surface: surface, buffer: pixelBuffer)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShutDown, self.stream === stream else { return }
            self.stream = nil
            self.onStop?(error)
        }
    }

    /// Frames are produced in Display P3 (SCStreamConfiguration.colorSpaceName). Core Animation color
    /// matches IOSurface contents by the surface's color space property, so tag surfaces that arrive
    /// without one (an untagged surface would be shown unmanaged and look oversaturated on sRGB panels).
    private static func tagColorSpaceIfNeeded(_ surface: IOSurfaceRef) {
        guard let plist = displayP3PropertyList,
              IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) == nil,
              IOSurfaceCopyValue(surface, kIOSurfaceICCProfile) == nil
        else { return }
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
    }
}

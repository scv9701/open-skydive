// Continuous screen perception for live mode (docs/LIVE.md §2.4): a low-rate ScreenCaptureKit
// stream of the main display feeds a FrameDiffer, which yields the regions that changed since
// the last observation and whether the screen has settled. Needs Screen Recording permission.
#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import SkydiveKit

public final class ScreenWatcher: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Capture rate. Low on purpose: the point is "where did something change, and has it
    /// stopped", not video; 4 fps keeps the cost negligible.
    public let fps: Int
    /// Width of the luminance frames the differ sees (~320 px: a 32×20 grid of ~10 px tiles).
    public let analysisWidth: Int
    /// Width of the captured frame kept for crops.
    public let keepWidth: Int
    /// Upper bound for the width of one crop sent to the model.
    public var maxCropWidth = 512
    public var jpegQuality = 0.6
    public let differ: FrameDiffer

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "open-skydive.screen-watcher", qos: .userInitiated)
    private var stream: SCStream?
    private var running = false
    /// Latest captured frame (≤ `keepWidth` px wide) for crops.
    private var lastImage: CGImage?
    /// The captured display in global points (top-left origin), and points per captured pixel.
    private var displayBounds = CGRect.zero
    private var pointsPerPixel = 1.0
    private var lastError: String?

    public init(fps: Int = 4, analysisWidth: Int = 320, keepWidth: Int = 1280, differ: FrameDiffer = FrameDiffer()) {
        self.fps = fps
        self.analysisWidth = analysisWidth
        self.keepWidth = keepWidth
        self.differ = differ
    }

    // MARK: Permission

    /// Screen Recording permission, without prompting.
    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt (or opens Settings). Only call this from an explicit user action:
    /// the prompt is alarming out of context, and macOS shows it only once per app anyway.
    @discardableResult
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    // MARK: Lifecycle

    public var isRunning: Bool { lock.withLock { running } }

    /// Why the last `start` failed or the stream stopped, if it did.
    public var error: String? { lock.withLock { lastError } }

    /// Starts watching the main display. Returns false (and stays stopped) without Screen
    /// Recording permission or when capture cannot start.
    ///
    /// `probe`: try ScreenCaptureKit even when `CGPreflightScreenCaptureAccess` says no. On recent
    /// macOS the preflight can stay false after the user allowed the app, and the capture call
    /// itself is the real test. Only from an explicit user action: without permission the system
    /// may show its prompt.
    @discardableResult
    public func start(probe: Bool = false) async -> Bool {
        if isRunning { return true }
        guard probe || Self.hasPermission else {
            lock.withLock { lastError = "Screen Recording not allowed" }
            return false
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                lock.withLock { lastError = "no display" }
                return false
            }
            // The HUD's own log scrolls while the agent works; if it were captured the screen
            // would never settle.
            let me = ProcessInfo.processInfo.processIdentifier
            let own = content.applications.filter { $0.processID == me }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])

            let bounds = CGDisplayBounds(display.displayID)
            let width = min(keepWidth, max(1, Int(bounds.width)))
            let height = max(1, Int((Double(width) * bounds.height / bounds.width).rounded()))
            let cfg = SCStreamConfiguration()
            cfg.width = width
            cfg.height = height
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            // The pointer moving is not the screen changing (and our own moves would count).
            cfg.showsCursor = false
            cfg.queueDepth = 4

            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            differ.reset()
            lock.withLock {
                self.stream = stream
                displayBounds = bounds
                pointsPerPixel = Double(bounds.width) / Double(width)
                lastImage = nil
            }
            try await stream.startCapture()
            lock.withLock { running = true; lastError = nil }
            return true
        } catch {
            lock.withLock { stream = nil; running = false; lastError = "\(error)" }
            return false
        }
    }

    public func stop() {
        let s: SCStream? = lock.withLock {
            defer { stream = nil; running = false }
            return stream
        }
        s?.stopCapture { _ in }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock {
            running = false
            self.stream = nil
            lastError = "\(error)"
        }
    }

    // MARK: Queries

    /// No change for the differ's settle time (250 ms).
    public var settled: Bool { differ.settled }

    /// Regions (`[x, y, w, h]`, global points) changed since the previous call.
    public func takeDirty() -> [[Double]] {
        isRunning ? differ.takeDirty() : []
    }

    /// Waits until the screen has settled, at most `maxMs`; returns the milliseconds waited.
    /// Waits at least one frame interval: a change caused by the action that was just executed
    /// only shows up in the next captured frame, and before that the screen looks settled.
    public func waitForSettle(maxMs: UInt64) async -> UInt64 {
        let start = FrameDiffer.monotonicMs()
        let minWait = min(maxMs, UInt64(1000 / max(1, fps)))
        while true {
            let elapsed = FrameDiffer.monotonicMs() - start
            if elapsed >= maxMs || !isRunning { return elapsed }
            if elapsed >= minWait, differ.settled { return elapsed }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    /// JPEG (base64) of `rect` (`[x, y, w, h]`, global points) from the latest frame, at most
    /// `maxCropWidth` px wide. Nil if there is no frame or the rect is off this display.
    public func crop(_ rect: [Double]) -> String? {
        guard rect.count == 4 else { return nil }
        let (image, bounds, ppp) = lock.withLock { (lastImage, displayBounds, pointsPerPixel) }
        guard let image else { return nil }
        let px = CGRect(x: (rect[0] - bounds.minX) / ppp, y: (rect[1] - bounds.minY) / ppp,
                        width: rect[2] / ppp, height: rect[3] / ppp)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !px.isNull, px.width >= 1, px.height >= 1, var cropped = image.cropping(to: px) else { return nil }
        if cropped.width > maxCropWidth, let scaled = Self.scale(cropped, toWidth: maxCropWidth) {
            cropped = scaled
        }
        return Self.jpeg(cropped, quality: jpegQuality)?.base64EncodedString()
    }

    // MARK: Frames

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete, // idle frames: nothing changed
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let (luma, lw, lh, factor) = Self.luminance(base: base, width: width, height: height,
                                                    bytesPerRow: bytesPerRow, targetWidth: analysisWidth)
        let (bounds, ppp) = lock.withLock { (displayBounds, pointsPerPixel) }
        differ.feed(width: lw, height: lh, luma: luma, scale: ppp * Double(factor),
                    originX: Double(bounds.minX), originY: Double(bounds.minY))

        // Copy the frame out: the stream reuses its buffers, and crops are cut later (at the
        // next observation), possibly long after this buffer went back to the pool.
        let data = Data(bytes: base, count: bytesPerRow * height)
        if let provider = CGDataProvider(data: data as CFData),
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: bytesPerRow, space: space,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                                        | CGBitmapInfo.byteOrder32Little.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
            lock.withLock { lastImage = image }
        }
    }

    /// BGRA → 8-bit luminance, box-averaged down by an integer factor to about `targetWidth`.
    static func luminance(base: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int,
                          targetWidth: Int) -> (luma: [UInt8], width: Int, height: Int, factor: Int) {
        let f = max(1, width / max(1, targetWidth))
        let lw = width / f, lh = height / f
        var out = [UInt8](repeating: 0, count: lw * lh)
        let px = base.assumingMemoryBound(to: UInt8.self)
        let n = f * f
        for ly in 0..<lh {
            for lx in 0..<lw {
                var sum = 0
                for y in (ly * f)..<(ly * f + f) {
                    var p = y * bytesPerRow + lx * f * 4
                    for _ in 0..<f {
                        // Rec. 601 weights in 8.8 fixed point; byte order is B, G, R, A.
                        sum += (29 * Int(px[p]) + 150 * Int(px[p + 1]) + 77 * Int(px[p + 2])) >> 8
                        p += 4
                    }
                }
                out[ly * lw + lx] = UInt8(clamping: sum / n)
            }
        }
        return (out, lw, lh, f)
    }

    static func scale(_ image: CGImage, toWidth w: Int) -> CGImage? {
        let h = max(1, Int((Double(image.height) * Double(w) / Double(image.width)).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
#endif

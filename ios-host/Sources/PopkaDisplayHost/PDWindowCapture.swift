import CoreMedia
import CoreVideo
import UIKit

/// ReplayKit-free capture: renders the guest app's key window into BGRA pixel buffers.
/// Works in-process, needs no permission prompt. Metal/video-only content may come out black
/// (drawHierarchy limitation); ordinary UIKit apps are fine.
final class PDWindowCapture: NSObject {
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Frames are produced only while this returns true.
    var isActive: () -> Bool = { true }
    /// Upper bound for the frame size in pixels (the tablet's decoder is configured for its own screen).
    var maxSize: () -> CGSize = { CGSize(width: 1600, height: 1600) }

    private var link: CADisplayLink?
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    func start(fps: Int = 30) {
        DispatchQueue.main.async {
            guard self.link == nil else { return }
            let displayLink = CADisplayLink(target: self, selector: #selector(self.tick))
            displayLink.preferredFramesPerSecond = fps
            displayLink.add(to: .main, forMode: .common)
            self.link = displayLink
        }
    }

    func stop() {
        DispatchQueue.main.async {
            self.link?.invalidate()
            self.link = nil
        }
    }

    static func targetWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let key = scene.windows.first(where: { $0.isKeyWindow && !($0 is PDOverlayWindow) }) { return key }
            if let any = scene.windows.first(where: { !($0 is PDOverlayWindow) && !$0.isHidden }) { return any }
        }
        return nil
    }

    @objc private func tick() {
        guard isActive(), let window = Self.targetWindow() else { return }
        let bounds = window.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        let screenScale = window.screen.scale
        let limit = maxSize()
        var factor = screenScale
        if limit.width > 0 { factor = min(factor, limit.width / bounds.width) }
        if limit.height > 0 { factor = min(factor, limit.height / bounds.height) }
        let width = max(64, Int(bounds.width * factor) & ~1)
        let height = max(64, Int(bounds.height * factor) & ~1)

        guard let buffer = makeBuffer(width: width, height: height) else { return }
        guard render(window: window, into: buffer, width: width, height: height) else { return }
        let nanos = Int64(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds)
        onFrame?(buffer, CMTime(value: nanos, timescale: 1_000_000_000))
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { return nil }
            pool = created
            poolWidth = width
            poolHeight = height
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func render(window: UIWindow, into buffer: CVPixelBuffer, width: Int, height: Int) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: base, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
        ) else { return false }

        // CGContext origin is bottom-left; UIKit expects top-left, in points.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / window.bounds.width, y: -CGFloat(height) / window.bounds.height)
        UIGraphicsPushContext(context)
        _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        UIGraphicsPopContext()
        return true
    }
}

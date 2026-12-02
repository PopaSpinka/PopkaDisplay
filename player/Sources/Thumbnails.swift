import AppKit
import AVFoundation
import SwiftUI

/// Posters and episode pictures: the poster file when there is one, else a frame of the video (at a tenth of it, no
/// later than 2 min — past the titles), cached in memory and in ~/Library/Caches.
actor Thumbnails {
    static let shared = Thumbnails()
    private var memory: [String: NSImage] = [:]
    private var running: [String: Task<NSImage?, Never>] = [:]
    private let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent((Bundle.main.bundleIdentifier ?? "com.popka.popkatv.local") + "/frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func image(poster: URL?, video: URL?) async -> NSImage? {
        guard let source = poster ?? video else { return nil }
        let stamp = (try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        let key = source.path + "|\(stamp)"
        if let image = memory[key] { return image }
        if let task = running[key] { return await task.value }
        let cache = folder.appendingPathComponent(String(format: "%016llx.jpg", Thumbnails.hash(key)))
        let task = Task<NSImage?, Never>.detached(priority: .utility) {
            if poster != nil { return Thumbnails.scaled(NSImage(contentsOf: source), max: 900) }
            if let cached = NSImage(contentsOf: cache) { return cached }
            guard let frame = await Thumbnails.frame(source) else { return nil }
            let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
            if let data = NSBitmapImageRep(cgImage: frame).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) {
                try? data.write(to: cache)
            }
            return image
        }
        running[key] = task
        let image = await task.value
        running[key] = nil
        if let image { memory[key] = image }
        return image
    }

    private static func frame(_ url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        let at = CMTime(seconds: min(duration.seconds * 0.1, 120), preferredTimescale: 600)
        return try? await generator.image(at: at).image
    }

    private static func scaled(_ image: NSImage?, max side: CGFloat) -> NSImage? {
        guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let k = min(1, side / CGFloat(Swift.max(cg.width, cg.height)))
        guard k < 1 else { return image }
        let w = Int(CGFloat(cg.width) * k), h = Int(CGFloat(cg.height) * k)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: w, height: h)) } ?? image
    }

    private static func hash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}

/// A picture of a film: the poster or a frame, filling its frame; dark grey until it loads.
struct Thumb: View {
    let poster: URL?
    let video: URL?
    var radius: CGFloat = 12
    var monochrome = false
    @State private var image: NSImage?
    var body: some View {
        GeometryReader { g in
            ZStack {
                Color(hex: 0x181818)
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: max(0, g.size.width - 1), height: max(0, g.size.height - 1)).clipped()
                        .saturation(monochrome ? 0 : 1)
                        .transition(.opacity)
                }
            }.frame(width: g.size.width, height: g.size.height).clipShape(RoundedRectangle(cornerRadius: radius))
        }
        .task(id: (poster ?? video)?.path ?? "") {
            let loaded = await Thumbnails.shared.image(poster: poster, video: video)
            withAnimation(.easeIn(duration: 0.2)) { image = loaded }
        }
        .accessibilityHidden(true)
    }
}

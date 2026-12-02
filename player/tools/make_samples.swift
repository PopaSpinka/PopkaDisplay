// Test films for PopkaTV: a sample library with movies and series, written by AVAssetWriter (H.264 and HEVC), each
// frame showing its number and time in big digits; every whole second a white square flashes and a 1 kHz beep sounds
// (60 ms) — to judge lip sync by eye and ear. Neutral generated content only.
//   xcrun swift player/tools/make_samples.swift <folder>
import AppKit
import AVFoundation
import CoreText

setvbuf(stdout, nil, _IOLBF, 0)
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/player-library", isDirectory: true)

struct Spec {
    let path: String
    let title: String
    let codec: AVVideoCodecType
    let width: Int, height: Int, fps: Int, seconds: Int
    let hue: CGFloat
}

let specs = [
    Spec(path: "Movies/Sample Movie/Sample Movie.mp4", title: "Sample Movie", codec: .h264, width: 1920, height: 1080, fps: 24, seconds: 150, hue: 0.58),
    Spec(path: "Movies/Ocean Colours.mov", title: "Ocean Colours", codec: .hevc, width: 1920, height: 1080, fps: 30, seconds: 120, hue: 0.47),
    Spec(path: "Series/Sample Series/Season 1/Episode 1.mp4", title: "Sample Series · 1", codec: .h264, width: 1280, height: 720, fps: 25, seconds: 60, hue: 0.08),
    Spec(path: "Series/Sample Series/Season 1/Episode 2.mp4", title: "Sample Series · 2", codec: .h264, width: 1280, height: 720, fps: 25, seconds: 60, hue: 0.92),
    Spec(path: "Series/Tiny Show S01E01.m4v", title: "Tiny Show S01E01", codec: .hevc, width: 1280, height: 720, fps: 30, seconds: 30, hue: 0.30),
    Spec(path: "Series/Tiny Show S01E02.m4v", title: "Tiny Show S01E02", codec: .hevc, width: 1280, height: 720, fps: 30, seconds: 30, hue: 0.75),
] + ["Mountain Light", "City Rhythm", "Quiet Forest", "Paper Boats"].enumerated().map { i, name in   // short ones, for a fuller grid
    Spec(path: "Movies/\(name)/\(name).mp4", title: name, codec: .h264, width: 1280, height: 720, fps: 24, seconds: 12, hue: [0.12, 0.85, 0.35, 0.65][i])
}

func color(_ h: CGFloat, _ s: CGFloat, _ b: CGFloat) -> CGColor { NSColor(hue: h.truncatingRemainder(dividingBy: 1), saturation: s, brightness: b, alpha: 1).cgColor }

func text(_ ctx: CGContext, _ string: String, size: CGFloat, at: CGPoint, bold: Bool = true, alpha: CGFloat = 1, mono: Bool = false) {
    let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .bold : .regular)
                    : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
    let attr = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha)])
    let line = CTLineCreateWithAttributedString(attr)
    ctx.textPosition = at
    CTLineDraw(line, ctx)
}

func drawFrame(_ ctx: CGContext, _ s: Spec, _ n: Int) {
    let w = CGFloat(s.width), h = CGFloat(s.height), k = h / 1080
    let t = Double(n) / Double(s.fps)
    let shift = CGFloat(t / 60)
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                              colors: [color(s.hue + shift, 0.75, 0.55), color(s.hue + 0.12 + shift, 0.8, 0.25)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
    // A bar sweeping across once a second: motion.
    let phase = CGFloat(t.truncatingRemainder(dividingBy: 1))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.18).cgColor)
    ctx.fill(CGRect(x: phase * (w + 120 * k) - 120 * k, y: 0, width: 120 * k, height: h))
    // The flash: the first frame of every second (the beep starts with it).
    if n % s.fps == 0 {
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: w - 300 * k, y: h - 300 * k, width: 220 * k, height: 220 * k))
    }
    text(ctx, s.title, size: 64 * k, at: CGPoint(x: 90 * k, y: h - 170 * k))
    let ms = Int((t * 1000).rounded())
    text(ctx, String(format: "%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000), size: 200 * k, at: CGPoint(x: 90 * k, y: h / 2 - 60 * k), mono: true)
    text(ctx, String(format: "frame %05d   %d fps   %@", n, s.fps, s.codec == .hevc ? "HEVC" : "H.264"), size: 54 * k,
         at: CGPoint(x: 90 * k, y: 140 * k), bold: false, alpha: 0.85, mono: true)
    text(ctx, "PopkaTV test video", size: 30 * k, at: CGPoint(x: 90 * k, y: 70 * k), bold: false, alpha: 0.6)
}

func audioBuffer(_ format: CMAudioFormatDescription, start: Int, count: Int, rate: Int) -> CMSampleBuffer? {
    var pcm = [Int16](repeating: 0, count: count * 2)
    for i in 0..<count {
        let sample = start + i
        let inSecond = sample % rate
        var v = 0.0
        if inSecond < rate * 60 / 1000 { v = sin(2 * .pi * 1000 * Double(sample) / Double(rate)) * 0.5 }
        let s = Int16(v * 32767)
        pcm[2 * i] = s; pcm[2 * i + 1] = s
    }
    var block: CMBlockBuffer?
    let bytes = count * 4
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                       offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
    guard let block else { return nil }
    pcm.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
    var sample: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
                                                         presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)),
                                                         packetDescriptions: nil, sampleBufferOut: &sample)
    return sample
}

func write(_ s: Spec) throws {
    let url = out.appendingPathComponent(s.path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : url.pathExtension == "m4v" ? .m4v : .mp4)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: s.codec, AVVideoWidthKey: s.width, AVVideoHeightKey: s.height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: s.width * s.height, AVVideoMaxKeyFrameIntervalKey: s.fps * 2],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: s.width, kCVPixelBufferHeightKey as String: s.height,
    ])
    let rate = 48_000
    var asbd = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                                           mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                           mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000])
    writer.add(video); writer.add(audio)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    let frames = s.seconds * s.fps, samples = s.seconds * rate
    var n = 0, a = 0
    while n < frames || a < samples {
        let vt = Double(n) / Double(s.fps), at = Double(a) / Double(rate)
        let videoFirst = n < frames && (vt <= at || a >= samples)
        let audioNow = a < samples && audio.isReadyForMoreMediaData && !(videoFirst && video.isReadyForMoreMediaData)
        if n < frames && video.isReadyForMoreMediaData && !audioNow {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { break }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: s.width, height: s.height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            drawFrame(ctx, s, n)
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: CMTimeScale(s.fps)))
            n += 1
            if n == frames { video.markAsFinished() }   // the writer waits for an unfinished input to interleave
        } else if audioNow {
            let count = min(1024, samples - a)
            if let b = audioBuffer(format!, start: a, count: count, rate: rate) { audio.append(b) }
            a += count
            if a == samples { audio.markAsFinished() }
        } else {
            usleep(500)
        }
    }
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { print("failed: \(s.path) — \(writer.error?.localizedDescription ?? "?")") }
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    print(String(format: "%@ — %d×%d %d fps %@ %d s, %.1f MB", s.path, s.width, s.height, s.fps, s.codec == .hevc ? "HEVC" : "H.264", s.seconds, Double(size) / 1e6))
}

func poster(_ path: String, _ title: String, _ hue: CGFloat) throws {
    let w = 600, h = 900
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                              colors: [color(hue, 0.7, 0.85), color(hue + 0.15, 0.85, 0.3)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(h)), end: CGPoint(x: CGFloat(w), y: 0), options: [])
    for i in 0..<7 {   // soft circles
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.07 + 0.02 * CGFloat(i % 3)).cgColor)
        let r = CGFloat(60 + i * 35)
        ctx.fillEllipse(in: CGRect(x: CGFloat((i * 137) % w) - r / 2, y: CGFloat(300 + (i * 211) % 500) - r / 2, width: r, height: r))
    }
    let words = title.split(separator: " ")
    for (i, word) in words.enumerated() {
        text(ctx, String(word).uppercased(), size: 74, at: CGPoint(x: 44, y: 220 - CGFloat(i) * 82 + CGFloat(words.count - 1) * 82))
    }
    text(ctx, "A PopkaTV test film", size: 24, at: CGPoint(x: 46, y: 70), bold: false, alpha: 0.75)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    let url = out.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88])!.write(to: url)
    print(path)
}

try poster("Movies/Sample Movie/poster.jpg", "Sample Movie", 0.58)
try poster("Series/Sample Series/poster.jpg", "Sample Series", 0.05)
for (i, name) in ["Mountain Light", "City Rhythm", "Quiet Forest", "Paper Boats"].enumerated() {
    try poster("Movies/\(name)/poster.jpg", name, [0.12, 0.85, 0.35, 0.65][i])
}
let only = CommandLine.arguments.count > 2 ? Set(CommandLine.arguments[2...]) : nil
for s in specs where only == nil || only!.contains(s.title) { try write(s) }
// Not playable by AVFoundation: listed under Settings as skipped.
try Data("not a real Matroska file".utf8).write(to: out.appendingPathComponent("Movies/Unsupported Sample.mkv"))
print("Movies/Unsupported Sample.mkv (a dummy, to be skipped)")

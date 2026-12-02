import AVFoundation
import CoreMedia
import VideoToolbox

/// The film's picture for PopkaDisplay's screens, made here from the same file the Mac plays.
///
/// AVPlayer plays the film on the Mac (picture and sound); its item timebase says at which host moment each frame of
/// the file is shown. This engine reads the same file a little ahead with its own AVAssetReader, encodes the frames
/// with VideoToolbox (H.264, real time, no frame reordering, a key frame on request) and sends each one to the hub
/// `lead` before its moment, stamped with that moment. The screen shows a frame exactly at its stamp — when the Mac shows
/// it and plays its sound. Nothing on the Mac is delayed.
///
/// The stamps of one live stream only grow, and the screen shows what it was sent. So while the film is on a screen,
/// a pause, a seek or a resume waits for the frames already sent (`freezeHorizon`): the Mac pauses when the last of them
/// is shown, and starts again no sooner than `startLead` from now. While paused, the frame on hold goes out again 4 times
/// a second (as the phone's player did), so the screen keeps it.
final class CastEngine: @unchecked Sendable {
    /// Stream times count from here (the app's start less 10 s: small positive numbers), in ms.
    static let epoch = machMs() - 10_000
    /// A frame goes out this long before its moment (ms): the screen must get, decode and show it in that time.
    static let lead = 250.0
    /// After a resume or a seek the Mac starts at least this long from now (ms): the reader, the first frame, the encoder.
    static let startLead = 300.0
    /// The frame on hold goes out this often, stamped `lead` ahead: the screen always has a frame for «now» (with
    /// less, the Pi counted itself behind — «buffering» — at a pause).
    private static let holdLead = lead, holdEvery = 200.0

    struct Source {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let timebase: CMTimebase
        let fps: Double
        let size: CGSize
    }

    /// After a key frame went to the hub (main thread): the screens waiting for one can start.
    var onKey: (() -> Void)?

    private let queue = DispatchQueue(label: "popkatv.cast", qos: .userInteractive)
    private let lock = NSLock()
    // under the lock
    private var lastMs = -Double.infinity
    private var frameMs = 1000.0 / 24
    private var live = false
    private var frozen = false
    private var generation = 0
    private var resyncFrom: CMTime?
    // on the queue
    private var source: Source?
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var pending: CMSampleBuffer?
    private var skipBefore = CMTime.zero
    private var held: CVPixelBuffer?
    private var heldPts = CMTime.invalid
    private var lastHold = 0.0
    private var seenGeneration = -1
    private var lastFrom: CMTime?
    private var playing = false
    private var wantKey = true
    private var encoder: H264Encoder?
    private var sink: ((Data) -> Void)?
    private var sid = ""
    private var timer: DispatchSourceTimer?
    private var stats = Stats()
    private var resyncAt = 0.0

    // MARK: from the player (main thread)

    /// The film the Mac plays now (nil: none). A new one ends nothing by itself: the cast link starts a new stream.
    func setSource(_ source: Source?) {
        lock.lock(); frameMs = 1000 / max(1, source?.fps ?? 24); lock.unlock()
        queue.async { [self] in
            closeReader()
            self.source = source
            held = nil; heldPts = .invalid
            encoder = nil
        }
    }

    /// A new live stream: frames go to `sink` (the hub) from a key frame on.
    func start(sid: String, sink: @escaping (Data) -> Void) {
        lock.lock(); live = true; frozen = false; lastMs = -.infinity; generation += 1; resyncFrom = nil; lock.unlock()
        queue.async { [self] in
            self.sid = sid; self.sink = sink
            wantKey = true; stats = Stats()
            // A new encoder for a new stream, made now: the first one takes ~0.3 s to start.
            encoder = source.flatMap { H264Encoder(source: $0.size, fps: $0.fps) }
            seenGeneration = -1
            if timer == nil {
                let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
                t.setEventHandler { [weak self] in self?.tick() }
                t.resume()
                timer = t
            }
            debugLog("cast \(sid): stream starts")
        }
    }

    func stop() {
        lock.lock(); live = false; frozen = false; lock.unlock()
        queue.async { [self] in
            timer?.cancel(); timer = nil
            sink = nil
            closeReader()
            encoder?.finish(); encoder = nil
            stats.flush(sid, force: true)
            debugLog("cast \(sid): stream ends")
        }
    }

    /// Something jumped (play, pause, seek): follow the player's timebase again; `from` — the item time it starts from.
    func resync(from: CMTime? = nil) {
        lock.lock(); generation += 1; resyncFrom = from; frozen = false; lock.unlock()
    }

    /// A second screen joins: a key frame now.
    func askKeyFrame() { queue.async { [self] in wantKey = true; lastHold = 0 } }

    /// The stream is live and frames went out: stop sending new ones and say until when (host ms) the screen has
    /// pictures. nil — nothing on a screen: the player may act at once.
    func freezeHorizon() -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard live else { return nil }
        frozen = true
        return lastMs.isFinite ? lastMs + CastEngine.epoch + frameMs : machMs()
    }

    /// Until when the screen has pictures (host ms) without freezing; nil — not live.
    func horizon() -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard live else { return nil }
        return lastMs.isFinite ? lastMs + CastEngine.epoch + frameMs : machMs()
    }

    var isLive: Bool { lock.lock(); defer { lock.unlock() }; return live }

    // MARK: the queue

    private func tick() {
        guard sink != nil, let src = source else { return }
        lock.lock()
        let gen = generation, from = resyncFrom, isFrozen = frozen
        lock.unlock()
        let now = machMs()
        let rate = CMTimebaseGetRate(src.timebase)
        if gen != seenGeneration {
            seenGeneration = gen
            lastFrom = from
            rebuild(src, playing: rate > 0, from: from, now: now)
        } else if (rate > 0) != playing, !isFrozen {
            // The player's rate came after the resync (setRate at a host time lands a moment later), or it changed by
            // itself (the end, a stall).
            rebuild(src, playing: rate > 0, from: lastFrom, now: now)
            lastFrom = nil
        }
        if isFrozen { return }
        if playing { pump(src, now: now) } else { hold(now: now) }
    }

    private func rebuild(_ src: Source, playing: Bool, from: CMTime?, now: Double) {
        closeReader()
        self.playing = playing
        resyncAt = now
        let half = CMTime(seconds: 0.5 / src.fps, preferredTimescale: 90_000)
        if playing {
            let ahead = CMSyncConvertTime(CMTime(value: Int64((now + CastEngine.startLead) * 1e6), timescale: 1_000_000_000),
                                          from: CMClockGetHostTimeClock(), to: src.timebase)
            var q = from.map { CMTimeMaximum($0, ahead) } ?? ahead
            if !q.isValid || q < .zero { q = .zero }
            openReader(src, at: q)
            skipBefore = q - half
            wantKey = true
            stats.firstAfterResync = true
            debugLog(String(format: "cast %@: playing from %.3f s", sid, q.seconds))
        } else {
            let pos = from ?? CMTimebaseGetTime(src.timebase)
            if held == nil || !heldPts.isValid || abs((heldPts - pos).seconds) > 1.5 / src.fps {
                if let (pb, pts) = frame(src, at: pos) { held = pb; heldPts = pts }
            }
            wantKey = true
            lastHold = 0
            debugLog(String(format: "cast %@: paused at %.3f s", sid, pos.seconds))
        }
    }

    /// Playing: every frame whose moment is within `lead` goes out now.
    private func pump(_ src: Source, now: Double) {
        while true {
            if pending == nil {
                guard let r = reader, r.status == .reading, let next = output?.copyNextSampleBuffer() else { return }
                pending = next
            }
            guard let sample = pending else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts < skipBefore || CMSampleBufferGetImageBuffer(sample) == nil { pending = nil; continue }
            let moment = CMSyncConvertTime(pts, from: src.timebase, to: CMClockGetHostTimeClock()).seconds * 1000
            if moment - now > CastEngine.lead { return }
            let ms = moment - CastEngine.epoch
            lock.lock(); let last = lastMs; lock.unlock()
            if moment < now + 10 || ms <= last {   // too late for the screen, or before what it already has
                stats.skipped += 1; pending = nil; continue
            }
            let pb = CMSampleBufferGetImageBuffer(sample)!
            if stats.firstAfterResync { stats.firstAfterResync = false; stats.startNote = String(format: "first frame %.0f ms after resync, %.0f ms ahead", now - resyncAt, moment - now) }
            send(pb, ms: ms, ahead: moment - now)
            held = pb; heldPts = pts
            pending = nil
        }
    }

    /// Paused: the frame on hold, again and again.
    private func hold(now: Double) {
        guard let held, now - lastHold >= CastEngine.holdEvery else { return }
        lock.lock(); let last = lastMs; lock.unlock()
        let ms = max(last + 1, now + CastEngine.holdLead - CastEngine.epoch)
        send(held, ms: ms, ahead: ms + CastEngine.epoch - now)
        lastHold = now
        stats.holds += 1
    }

    private func send(_ pb: CVPixelBuffer, ms: Double, ahead: Double) {
        guard let src = source, let sink else { return }
        if encoder == nil { encoder = H264Encoder(source: src.size, fps: src.fps) }
        guard let encoder else { return }
        let key = wantKey
        wantKey = false
        lock.lock(); lastMs = ms; lock.unlock()
        let sid = self.sid, submitted = machMs()
        stats.sent += 1; stats.lead(ahead)
        encoder.encode(pb, ms: ms, key: key) { [weak self] annexB, isKey in
            let header: [String: Any] = ["t": "frame", "sid": sid, "ms": ms, "key": isKey, "w": Int(encoder.width), "h": Int(encoder.height)]
            guard let json = try? JSONSerialization.data(withJSONObject: header) else { return }
            var length = UInt32(json.count).littleEndian
            var data = Data(bytes: &length, count: 4)
            data.append(json); data.append(annexB)
            sink(data)
            guard let self else { return }
            let took = machMs() - submitted
            self.queue.async {
                self.stats.encoded(took, bytes: annexB.count, key: isKey)
                self.stats.flush(sid, force: false)
            }
            if isKey { DispatchQueue.main.async { self.onKey?() } }
        }
    }

    // MARK: reading the file

    private func openReader(_ src: Source, at time: CMTime) {
        guard let r = try? AVAssetReader(asset: src.asset) else { return }
        r.timeRange = CMTimeRange(start: time, duration: .positiveInfinity)
        let o = AVAssetReaderTrackOutput(track: src.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        o.alwaysCopiesSampleData = false
        guard r.canAdd(o) else { return }
        r.add(o)
        guard r.startReading() else { debugLog("cast: reader failed — \(r.error?.localizedDescription ?? "?")"); return }
        reader = r; output = o; pending = nil
    }

    private func closeReader() {
        reader?.cancelReading(); reader = nil; output = nil; pending = nil
    }

    /// The frame on screen at `time` (the last one starting no later than it).
    private func frame(_ src: Source, at time: CMTime) -> (CVPixelBuffer, CMTime)? {
        let start = CMTimeMaximum(.zero, time - CMTime(seconds: 1, preferredTimescale: 600))
        openReader(src, at: start)
        defer { closeReader() }
        var best: (CVPixelBuffer, CMTime)?
        let edge = time + CMTime(seconds: 0.25 / src.fps, preferredTimescale: 90_000)
        while let r = reader, r.status == .reading, let s = output?.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(s)
            guard let pb = CMSampleBufferGetImageBuffer(s) else { continue }
            if pts > edge { if best == nil { best = (pb, pts) }; break }
            best = (pb, pts)
        }
        return best
    }

    // MARK: numbers for the debug log

    private struct Stats {
        var sent = 0, keys = 0, skipped = 0, holds = 0, bytes = 0
        var leadMin = Double.infinity, leadMax = 0.0, leadSum = 0.0
        var encMax = 0.0, encSum = 0.0, encCount = 0
        var since = machMs()
        var firstAfterResync = true
        var startNote = ""
        mutating func lead(_ v: Double) { leadMin = min(leadMin, v); leadMax = max(leadMax, v); leadSum += v }
        mutating func encoded(_ ms: Double, bytes: Int, key: Bool) { encMax = max(encMax, ms); encSum += ms; encCount += 1; self.bytes += bytes; if key { keys += 1 } }
        mutating func flush(_ sid: String, force: Bool) {
            let now = machMs()
            guard force || now - since >= 5000, sent > 0 || holds > 0 else { return }
            debugLog(String(format: "cast %@: %.1f s — sent %d (hold %d, key %d), skipped %d, ahead %.0f/%.0f/%.0f ms (min/avg/max), encode %.1f/%.1f ms (avg/max), %.1f Mbit/s%@",
                            sid, (now - since) / 1000, sent, holds, keys, skipped, leadMin.isFinite ? leadMin : 0, sent > 0 ? leadSum / Double(sent) : 0, leadMax,
                            encCount > 0 ? encSum / Double(encCount) : 0, encMax, Double(bytes) * 8 / max(1, now - since) / 1000,
                            startNote.isEmpty ? "" : "; " + startNote))
            let keep = firstAfterResync
            self = Stats(); firstAfterResync = keep
        }
    }
}

/// VideoToolbox H.264: hardware, real time, no B-frames, Annex B out (SPS and PPS before each key frame). The source
/// is scaled down to 1920×1080 at most — the Raspberry Pi decodes H.264 on its CPU.
final class H264Encoder: @unchecked Sendable {
    let width: Int32, height: Int32
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?

    init?(source: CGSize, fps: Double) {
        let k = min(1, 1920 / max(1, source.width), 1080 / max(1, source.height))
        width = Int32((source.width * k / 2).rounded()) * 2
        height = Int32((source.height * k / 2).rounded()) * 2
        guard width > 0, height > 0 else { return nil }
        var s: VTCompressionSession?
        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        if VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264, encoderSpecification: lowLatency,
                                      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                      compressionSessionOut: &s) != noErr {
            guard VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                             imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                             compressionSessionOut: &s) == noErr else { return nil }
        }
        guard let s else { return nil }
        let bits = min(12_000_000, max(3_000_000, Double(width) * Double(height) * max(24, fps) * 0.15))
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: Int(bits),
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 240,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
        ]
        for (key, value) in props { VTSessionSetProperty(s, key: key, value: value as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        debugLog("encoder: H.264 \(width)×\(height), \(Int(bits / 1000)) kbit/s")
    }

    deinit { finish() }

    func finish() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        transfer = nil
    }

    func encode(_ source: CVPixelBuffer, ms: Double, key: Bool, done: @escaping (Data, Bool) -> Void) {
        guard let session, let pb = fit(source) else { return }
        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: Int64(ms * 1000), timescale: 1_000_000),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let (data, isKey) = H264Encoder.annexB(sample) else { return }
            done(data, isKey)
        }
    }

    /// The encoder's size: a bigger source is scaled down.
    private func fit(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(pb) == Int(width) && CVPixelBufferGetHeight(pb) == Int(height) { return pb }
        if pool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                        kCVPixelBufferWidthKey as String: Int(width), kCVPixelBufferHeightKey as String: Int(height),
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        }
        guard let pool, let transfer else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, VTPixelTransferSessionTransferImage(transfer, from: pb, to: out) == noErr else { return nil }
        return out
    }

    static func annexB(_ sample: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !notSync }
        let start: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                                                                      parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer {
                    out.append(contentsOf: start); out.append(pointer, count: size)
                }
            }
        }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes) == noErr else { return nil }
        var i = 0
        while i + 4 <= length {
            let n = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard n > 0, i + n <= length else { break }
            out.append(contentsOf: start); out.append(contentsOf: bytes[i..<i + n])
            i += n
        }
        return (out, isKey)
    }
}

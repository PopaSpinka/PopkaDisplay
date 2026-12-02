// Пробник аппаратного кодера VideoToolbox (M3 Pro): откуда время сжатия.
//   venc_probe [WxH[@fps] …] [ll|noll] [pace=75|serial|burst] [n=300|sec=N] [speed] [delay0] [h264] [maxqp=N] [fps=N] [ltr]
//              [par] [out=файл]
//   ltr — опорные кадры дальнего действия; out — записать поток (Annex B) для проверки распаковки на Pi или планшете;
//   par — все размеры одновременно, каждый своим кодером и своей частотой (два экрана: Pi и планшет);
//   sec — длительность вместо числа кадров (n = sec × частота у каждого).
//   ack — подтверждать кодеру каждый LTR сразу (как приёмник), ackfirst — только первый; refs=N — ReferenceBufferCount (сколько опорных держать)
// Кадры готовятся заранее (8 разных, с текстом-узором и едущим окном), чтобы заполнение не мешало замеру.
// Время — от подачи кадра в кодер до сжатого (обратный вызов VideoToolbox).
import Foundation
import VideoToolbox
import CoreVideo

let a = CommandLine.arguments.dropFirst()
let fps = a.first { $0.hasPrefix("fps=") }.flatMap { Double($0.dropFirst(4)) } ?? 74.964
struct Job { let w: Int32, h: Int32, fps: Double, codec: CMVideoCodecType, soft: Bool }
// размер: WxH[@частота][:h264][:sw] — у каждого свой кодек; sw — программный кодер VideoToolbox (без блока сжатия)
let sizes: [Job] = a.compactMap { s in
  let parts = s.split(separator: ":"); let at = parts[0].split(separator: "@"); let p = at[0].split(separator: "x")
  guard p.count == 2, let w = Int32(p[0]), let h = Int32(p[1]) else { return nil }
  return Job(w: w, h: h, fps: at.count > 1 ? Double(at[1]) ?? fps : fps,
             codec: parts.contains("h264") || a.contains("h264") ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
             soft: parts.contains("sw"))
}
let parallel = a.contains("par")
let seconds = a.first { $0.hasPrefix("sec=") }.flatMap { Double($0.dropFirst(4)) }
let lowLatency = !a.contains("noll")
let pace = a.first { $0.hasPrefix("pace=") }.map { String($0.dropFirst(5)) } ?? "75"
let count = a.first { $0.hasPrefix("n=") }.flatMap { Int($0.dropFirst(2)) } ?? 300
let speed = a.contains("speed")
let delay0 = a.contains("delay0")
let bitrate = a.first { $0.hasPrefix("br=") }.flatMap { Double($0.dropFirst(3)) } ?? 40   // Мбит/с
let maxQP = a.first { $0.hasPrefix("maxqp=") }.flatMap { Int($0.dropFirst(6)) }
let ltr = a.contains("ltr")
let ackLTR = a.contains("ack") || a.contains("ackfirst")   // подтверждать кодеру LTR — как приёмник, распаковавший кадр
let ackFirst = a.contains("ackfirst")   // подтвердить только первый: кодер держит его опорным всё дальше в прошлом
let refs = a.first { $0.hasPrefix("refs=") }.flatMap { Int($0.dropFirst(5)) }   // ReferenceBufferCount
let outPath = a.first { $0.hasPrefix("out=") }.map { String($0.dropFirst(4)) }
var outData = Data()

// Сжатый кадр VideoToolbox (NAL с длиной впереди) → Annex B; перед опорным — VPS/SPS/PPS (или SPS/PPS).
func annexB(_ sb: CMSampleBuffer) -> Data {
  var d = Data(); let sc: [UInt8] = [0, 0, 0, 1]
  let notSync = ((CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
  if !notSync, let fd = CMSampleBufferGetFormatDescription(sb) {
    var n = 0
    let hevc = CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_HEVC
    if hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil) }
    else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil) }
    for i in 0..<n {
      var ptr: UnsafePointer<UInt8>?; var len = 0
      if hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
      else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
      if let ptr { d.append(contentsOf: sc); d.append(ptr, count: len) }
    }
  }
  guard let bb = CMSampleBufferGetDataBuffer(sb) else { return d }
  var total = 0; var base: UnsafeMutablePointer<CChar>?
  CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &base)
  guard let p = base else { return d }
  var o = 0
  while o + 4 <= total {
    let l = Int(UInt32(bigEndian: UnsafeRawPointer(p + o).loadUnaligned(as: UInt32.self)))
    d.append(contentsOf: sc); d.append(Data(bytes: p + o + 4, count: min(l, total - o - 4))); o += 4 + l
  }
  return d
}

var tb = mach_timebase_info(); mach_timebase_info(&tb)
func ms(_ d: UInt64) -> Double { Double(d) * Double(tb.numer) / Double(tb.denom) / 1e6 }

func makeFrames(_ w: Int, _ h: Int) -> [CVPixelBuffer] {
  var out = [CVPixelBuffer]()
  let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
  for i in 0..<8 {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
    CVPixelBufferLockBaseAddress(pb!, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(pb!, 0)!.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb!, 0)
    // фон — «текст»: мелкий узор; окно 900×600 едет на 40 пикселей за кадр
    for r in 0..<h { let row = y + r * bpr; for c in 0..<w { row[c] = ((c / 3 ^ r / 2) & 7) == 0 ? 30 : 225 } }
    let ox = (i * 40) % max(w - 900, 1), oy = min(200 + i * 10, max(h - 600, 0))
    for r in 0..<min(600, h) { let row = y + (oy + r) * bpr; for c in 0..<min(900, w) { row[ox + c] = (((c / 4) ^ (r / 9)) & 5) == 0 ? 20 : 240 } }
    let uv = CVPixelBufferGetBaseAddressOfPlane(pb!, 1)!.assumingMemoryBound(to: UInt8.self)
    memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb!, 1) * h / 2)
    CVPixelBufferUnlockBaseAddress(pb!, [])
    out.append(pb!)
  }
  return out
}

func run(_ job: Job) {
  let w = job.w, h = job.h, fps = job.fps, codec = job.codec
  let count = seconds.map { Int($0 * fps) } ?? count
  var spec: [CFString: Any] = job.soft ? [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false]
                                       : [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
  if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
  var s: VTCompressionSession?
  let st = VTCompressionSessionCreate(allocator: nil, width: w, height: h, codecType: codec, encoderSpecification: spec as CFDictionary,
                                      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
  guard st == noErr, let sess = s else { print("\(w)×\(h): сессия не создана (\(st))"); return }
  func set(_ k: CFString, _ v: CFTypeRef) -> String { let r = VTSessionSetProperty(sess, key: k, value: v); return r == noErr ? "" : " [\(k): \(r)]" }
  var notes = ""
  notes += set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
  notes += set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
  notes += set(kVTCompressionPropertyKey_AverageBitRate, Int(bitrate * 1e6) as CFNumber)
  notes += set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
  if codec == kCMVideoCodecType_HEVC { notes += set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel) }
  if speed { notes += set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue) }
  if delay0 { notes += set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber) }
  if let q = maxQP { notes += set(kVTCompressionPropertyKey_MaxAllowedFrameQP, q as CFNumber) }
  if ltr { notes += set(kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue) }
  if let n = refs { notes += set(kVTCompressionPropertyKey_ReferenceBufferCount, n as CFNumber) }
  VTCompressionSessionPrepareToEncodeFrames(sess)
  let frames = makeFrames(Int(w), Int(h))

  final class R: @unchecked Sendable { let lock = NSLock(); var lat = [Double](); var bytes = [Int](); var done = DispatchSemaphore(value: 0); var errs = 0; var tokens = [Int](); var acked = false; var call = [Double]() }
  let r = R()
  let period = UInt64(1e9 / fps * Double(tb.denom) / Double(tb.numer))
  let t0 = mach_absolute_time()
  for i in 0..<count {
    if pace == "75" { mach_wait_until(t0 + UInt64(i) * period) }
    let sub = mach_absolute_time()
    r.lock.lock(); let acks = r.tokens; r.tokens.removeAll(); r.lock.unlock()
    let props: CFDictionary? = acks.isEmpty ? nil : [kVTEncodeFrameOptionKey_AcknowledgedLTRTokens: acks as CFArray] as CFDictionary
    let callStart = mach_absolute_time()
    defer { r.lock.lock(); if i >= 15 { r.call.append(ms(mach_absolute_time() - callStart)) }; r.lock.unlock() }
    VTCompressionSessionEncodeFrame(sess, imageBuffer: frames[i % 8], presentationTimeStamp: CMTime(value: Int64(i), timescale: Int32(fps.rounded())),
                                    duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, flags, sb in
      let t = mach_absolute_time()
      r.lock.lock()
      if status != noErr || sb == nil { r.errs += 1; if r.errs <= 10 && a.contains("v") { print("  кадр \(i): status \(status), flags \(flags.rawValue), sb \(sb == nil ? "нет" : "есть")") } } else {
        if i >= 15 { r.lat.append(ms(t - sub)); r.bytes.append(CMSampleBufferGetTotalSampleSize(sb!)) }
        if ackLTR, let att = (CMSampleBufferGetSampleAttachmentsArray(sb!, createIfNecessary: false) as? [[CFString: Any]])?.first,
           let tok = (att[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber)?.intValue, !(ackFirst && r.acked) {
          r.tokens.append(tok); r.acked = true
        }
        if outPath != nil && !parallel { outData.append(annexB(sb!)) }
      }
      r.lock.unlock()
      if pace == "serial" { r.done.signal() }
    }
    if pace == "serial" { r.done.wait() }
  }
  VTCompressionSessionCompleteFrames(sess, untilPresentationTimeStamp: .invalid)
  let total = ms(mach_absolute_time() - t0)
  VTCompressionSessionInvalidate(sess)
  let l = r.lat.sorted()
  guard !l.isEmpty else { print("\(w)×\(h): нет кадров, ошибок \(r.errs)"); return }
  let kb = Double(r.bytes.reduce(0, +)) / Double(r.bytes.count) / 1024
  let cl = r.call.sorted()
  if !cl.isEmpty { print(String(format: "   %d×%d: вызов EncodeFrame держит медиана %.2f / 95%% %.2f / макс %.2f мс", w, h, cl[cl.count / 2], cl[cl.count * 95 / 100], cl.last!)) }
  print(String(format: "%@ %4d×%-4d@%.0f %@ %@%@%@%@: сжатие медиана %5.2f / 95%% %5.2f / макс %5.2f мс; кадр %4.0f КБ; %5.1f к/с; ошибок %d%@",
               (codec == kCMVideoCodecType_HEVC ? "HEVC" : "H264") + (job.soft ? " sw" : ""), w, h, fps, lowLatency ? "LL" : "обычн", pace,
               speed ? " speed" : "", delay0 ? " delay0" : "", maxQP.map { " maxqp=\($0)" } ?? "",
               l[l.count / 2], l[min(l.count - 1, Int(Double(l.count) * 0.95))], l.last!, kb, Double(count) / total * 1000, r.errs, notes))
}

let list = sizes.isEmpty ? [Job(w: 2560, h: 1440, fps: fps, codec: a.contains("h264") ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC, soft: false)] : sizes
if parallel {
  let g = DispatchGroup()
  for j in list { g.enter(); Thread { run(j); g.leave() }.start() }
  g.wait()
} else {
  for j in list { run(j) }
}
if let p = outPath { try! outData.write(to: URL(fileURLWithPath: p)); print("поток:", p, outData.count / 1024, "КБ") }

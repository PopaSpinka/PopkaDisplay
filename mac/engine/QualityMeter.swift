// Мерило чёткости: каждый сжатый кадр распаковывается здесь же, на Mac (VideoToolbox), и сравнивается с кадром
// захвата точка в точку. Распаковка HEVC по стандарту побитно одинакова — на Pi те же точки (сверка — docs/STREAM.md,
// «Чёткость»). Считается по яркости (Y): PSNR всего кадра; PSNR «деталей» — блоков 16×16, где в исходном кадре есть
// перепады (текст, линии, края), — там сжатие заметнее всего; худший блок кадра. И по цвету (UV) — PSNR.
// В конце — картинки: исходный кусок, распакованный и разница ×8 (худший кадр движения и последний кадр).
//   popkad quality …
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

final class QualityMeter: @unchecked Sendable {
  struct Rec { let id: UInt32; let bytes: Int; let repeated: Bool; let psnr, detail, worstBlock, uv: Double; let t: UInt64 }
  private let queue = DispatchQueue(label: "popkad.quality", qos: .utility)
  private let lock = NSLock()
  private var dec: VTDecompressionSession?
  private var recs: [Rec] = []
  private var worst: (Double, CVPixelBuffer, CVPixelBuffer, Int, Int)?   // PSNR деталей, исходный, распакованный, блок x, y
  private var last: (CVPixelBuffer, CVPixelBuffer)?

  /// Из колбэка кодера: исходный кадр (копируется сразу — буфер захвата нужен обратно) и сжатый.
  func add(source pb: CVPixelBuffer, encoded sb: CMSampleBuffer, id: UInt32, bytes: Int, repeated: Bool) {
    guard let src = QualityMeter.copy(pb) else { return }
    let t = nowNs()
    queue.async { [self] in
      guard let out = decode(sb) else { return }
      let m = QualityMeter.compare(src, out)
      lock.lock()
      recs.append(Rec(id: id, bytes: bytes, repeated: repeated, psnr: m.psnr, detail: m.detail, worstBlock: m.worst, uv: m.uv, t: t))
      if !repeated, worst == nil || m.detail < worst!.0 { worst = (m.detail, src, out, m.wx, m.wy) }
      last = (src, out)
      lock.unlock()
    }
  }

  private func decode(_ sb: CMSampleBuffer) -> CVPixelBuffer? {
    if dec == nil {
      guard let fd = CMSampleBufferGetFormatDescription(sb) else { return nil }
      let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
      var s: VTDecompressionSession?
      guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                         imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                         decompressionSessionOut: &s) == noErr else { return nil }
      dec = s
    }
    var result: CVPixelBuffer?
    VTDecompressionSessionDecodeFrame(dec!, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, img, _, _ in
      if status == noErr { result = img }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(dec!)
    return result
  }

  static func copy(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
    var out: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    guard CVPixelBufferCreate(nil, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), CVPixelBufferGetPixelFormatType(pb),
                              attrs as CFDictionary, &out) == kCVReturnSuccess, let o = out else { return nil }
    CVBufferPropagateAttachments(pb, o)
    CVPixelBufferLockBaseAddress(pb, .readOnly); CVPixelBufferLockBaseAddress(o, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly); CVPixelBufferUnlockBaseAddress(o, []) }
    for p in 0..<CVPixelBufferGetPlaneCount(pb) {
      let h = CVPixelBufferGetHeightOfPlane(pb, p)
      let a = CVPixelBufferGetBytesPerRowOfPlane(pb, p), b = CVPixelBufferGetBytesPerRowOfPlane(o, p)
      let s = CVPixelBufferGetBaseAddressOfPlane(pb, p)!, d = CVPixelBufferGetBaseAddressOfPlane(o, p)!
      for y in 0..<h { memcpy(d + y * b, s + y * a, min(a, b)) }
    }
    return o
  }

  struct Match { var psnr, detail, worst, uv: Double; var wx, wy: Int }

  static func psnr(_ sse: Double, _ n: Double) -> Double { sse <= 0 ? 99 : min(99, 10 * log10(255 * 255 * n / sse)) }

  /// Сравнение двух NV12 одного размера.
  static func compare(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Match {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = min(CVPixelBufferGetWidth(a), CVPixelBufferGetWidth(b)), h = min(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b))
    let ya = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let ra = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var all = 0.0, det = 0.0, detN = 0.0
    var worst = 99.0, wx = 0, wy = 0
    let B = 16
    for by in stride(from: 0, to: h - B + 1, by: B) {
      for bx in stride(from: 0, to: w - B + 1, by: B) {
        var sse = 0, sum = 0, sum2 = 0
        for y in by..<(by + B) {
          let pa = ya + y * ra, pb = yb + y * rb
          for x in bx..<(bx + B) {
            let v = Int(pa[x]), d = v - Int(pb[x])
            sse += d * d; sum += v; sum2 += v * v
          }
        }
        all += Double(sse)
        let n = Double(B * B), varc = Double(sum2) / n - pow(Double(sum) / n, 2)
        if varc > 400 {   // σ > 20 — перепады: текст, линии, края
          det += Double(sse); detN += n
          let p = psnr(Double(sse), n)
          if p < worst { worst = p; wx = bx; wy = by }
        }
      }
    }
    // цвет: UV — пары байт, половинное разрешение
    let ua = CVPixelBufferGetBaseAddressOfPlane(a, 1)!.assumingMemoryBound(to: UInt8.self)
    let ub = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
    let ura = CVPixelBufferGetBytesPerRowOfPlane(a, 1), urb = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
    var uv = 0.0
    for y in 0..<(h / 2) {
      let pa = ua + y * ura, pb = ub + y * urb
      var s = 0
      for x in 0..<w { let d = Int(pa[x]) - Int(pb[x]); s += d * d }
      uv += Double(s)
    }
    return Match(psnr: psnr(all, Double(w * h)), detail: detN > 0 ? psnr(det, detN) : 99, worst: worst,
                 uv: psnr(uv, Double(w * h / 2)), wx: wx, wy: wy)
  }

  /// Итог: по кадрам движения и по повторам «экран стоит» — медиана, 5 % худших, худший; картинки — в dir.
  func finish(dir: String?) -> String {
    queue.sync {}
    lock.lock(); let r = recs; let wst = worst; let lst = last; lock.unlock()
    guard !r.isEmpty else { return "чёткость: кадров нет" }
    func line(_ name: String, _ v: [Rec]) -> String {
      guard !v.isEmpty else { return "" }
      func q(_ k: KeyPath<Rec, Double>, _ p: Double) -> Double { let s = v.map { $0[keyPath: k] }.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }
      let kb = v.map { Double($0.bytes) / 1000 }.sorted()
      return String(format: "   %@ (%d): PSNR кадра %.1f / 5%% худших %.1f дБ; детали (текст, края) %.1f / %.1f / худший %.1f; худший блок 16×16 — медиана %.1f, худший %.1f; цвет %.1f; кадр %.0f КБ\n",
                    name, v.count, q(\.psnr, 0.5), q(\.psnr, 0.05), q(\.detail, 0.5), q(\.detail, 0.05), q(\.detail, 0),
                    q(\.worstBlock, 0.5), q(\.worstBlock, 0), q(\.uv, 0.5), kb[kb.count / 2])
    }
    var s = "== чёткость (распаковано на Mac, сравнение с захватом точка в точку)\n"
    s += line("кадры с переменами", r.filter { !$0.repeated })
    s += line("повторы «экран стоит»", r.filter { $0.repeated })
    s += line("большие (> 200 КБ: смена всего экрана)", r.filter { !$0.repeated && $0.bytes > 200_000 })
    if let d = dir {
      try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
      if let w = wst { QualityMeter.crop(w.1, w.2, x: w.3, y: w.4, path: d + "/worst.png"); s += "   картинка худшего кадра: \(d)/worst.png\n" }
      if let l = lst {
        QualityMeter.writeRaw(l.1, path: d + "/last-mac.nv12")   // для сверки с кадром, что распаковал Pi (tools/pi shot)
        let m = QualityMeter.compare(l.0, l.1)
        QualityMeter.crop(l.0, l.1, x: m.wx, y: m.wy, path: d + "/last.png"); s += "   картинка последнего кадра: \(d)/last.png\n"
      }
    }
    return s
  }

  /// NV12 строками, без добивки строк — как tools/pi shot.
  static func writeRaw(_ pb: CVPixelBuffer, path: String) {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var d = Data(capacity: w * h * 3 / 2)
    for p in 0..<2 {
      let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!.assumingMemoryBound(to: UInt8.self), r = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
      for y in 0..<(p == 0 ? h : h / 2) { d.append(base + y * r, count: w) }
    }
    try? d.write(to: URL(fileURLWithPath: path))
  }

  /// Кусок 480×240 вокруг блока: исходный | распакованный | разница ×8 (по яркости), рядом, в PNG.
  static func crop(_ a: CVPixelBuffer, _ b: CVPixelBuffer, x: Int, y: Int, path: String) {
    let W = 480, H = 240
    let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    let x0 = max(0, min(w - W, x - W / 2)), y0 = max(0, min(h - H, y - H / 2))
    let ctx = CIContext()
    func rgb(_ pb: CVPixelBuffer) -> CGImage? {
      let img = CIImage(cvPixelBuffer: pb)
      return ctx.createCGImage(img, from: CGRect(x: x0, y: h - y0 - H, width: W, height: H))   // CIImage — начало снизу
    }
    guard let ia = rgb(a), let ib = rgb(b) else { return }
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let out = CGContext(data: nil, width: W * 3 + 8, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    out.setFillColor(CGColor(gray: 0.5, alpha: 1)); out.fill(CGRect(x: 0, y: 0, width: W * 3 + 8, height: H))
    out.draw(ia, in: CGRect(x: 0, y: 0, width: W, height: H))
    out.draw(ib, in: CGRect(x: W + 4, y: 0, width: W, height: H))
    // разница по яркости ×8
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    let ya = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let ra = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var diff = [UInt8](repeating: 0, count: W * H)
    for yy in 0..<H { for xx in 0..<W {
      let d = abs(Int(ya[(y0 + yy) * ra + x0 + xx]) - Int(yb[(y0 + yy) * rb + x0 + xx]))
      diff[yy * W + xx] = UInt8(min(255, d * 8))
    } }
    CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly)
    if let prov = CGDataProvider(data: Data(diff) as CFData),
       let di = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: W, space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGBitmapInfo(rawValue: 0), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
      out.draw(di, in: CGRect(x: W * 2 + 8, y: 0, width: W, height: H))
    }
    guard let img = out.makeImage(), let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dst, img, nil)
    CGImageDestinationFinalize(dst)
  }
}

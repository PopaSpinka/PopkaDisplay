// Пробник цвета: что теряется до сжатия — цвет в половинном разрешении (4:2:0) и узкий диапазон (16–235).
// Виртуальный дисплей 2560×1440 с картинкой: серая лестница 0…255, цветной текст на белом и белый на цветном,
// тонкие цветные линии, цветные переходы. ScreenCaptureKit снимает её трижды: BGRA (так её показал бы монитор
// по кабелю), NV12 узкий (как сейчас идёт на Pi) и NV12 полный. NV12 переводится обратно в RGB по BT.709
// (цвет растягивается на 2×2 — ближайший и билинейно) и сравнивается с BGRA по участкам.
//   color_probe [out=папка] — ещё картинки кусков: кабель | узкий | полный (×4)
import AppKit
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

let outDir = CommandLine.arguments.first { $0.hasPrefix("out=") }.map { String($0.dropFirst(4)) }
let W = 2560, H = 1440

let desc = CGVirtualDisplayDescriptor()
desc.name = "PopkaDisplay color probe"; desc.vendorID = 0x504B; desc.productID = 3; desc.serialNum = 3
desc.maxPixelsWide = UInt32(W); desc.maxPixelsHigh = UInt32(H)
desc.sizeInMillimeters = CGSize(width: 597, height: 336)
desc.queue = DispatchQueue(label: "vd")
guard let vd = CGVirtualDisplay(descriptor: desc) else { print("дисплей не создан"); exit(1) }
let vs = CGVirtualDisplaySettings()
vs.hiDPI = 0
vs.modes = [CGVirtualDisplayMode(width: UInt32(W), height: UInt32(H), refreshRate: 60)]
_ = vd.apply(vs)
let displayID = vd.displayID

// участки картинки (в точках экрана, начало сверху)
struct Zone { let name: String; let rect: CGRect }
let zones = [
  Zone(name: "серая лестница 0…255", rect: CGRect(x: 0, y: 100, width: 2560, height: 60)),
  Zone(name: "цветной текст на белом", rect: CGRect(x: 40, y: 200, width: 1200, height: 260)),
  Zone(name: "белый текст на цветном", rect: CGRect(x: 1300, y: 200, width: 1200, height: 260)),
  Zone(name: "тонкие цветные линии", rect: CGRect(x: 40, y: 500, width: 1200, height: 200)),
  Zone(name: "цветные переходы", rect: CGRect(x: 1300, y: 500, width: 1200, height: 200)),
  Zone(name: "чёрный текст на белом", rect: CGRect(x: 40, y: 740, width: 1200, height: 200)),
]

final class Pic: NSView {
  override var isFlipped: Bool { true }
  override func draw(_ r: NSRect) {
    NSColor(white: 0.93, alpha: 1).setFill(); bounds.fill()
    for v in 0..<256 {   // лестница: по 10 точек на уровень
      NSColor(srgbRed: CGFloat(v) / 255, green: CGFloat(v) / 255, blue: CGFloat(v) / 255, alpha: 1).setFill()
      NSRect(x: v * 10, y: 100, width: 10, height: 60).fill()
    }
    let colors: [NSColor] = [.systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemPink]
    NSColor.white.setFill(); NSRect(x: 40, y: 200, width: 1200, height: 260).fill()
    for (i, c) in colors.enumerated() {
      ("Цветной текст: экран кадр Малинка 0123456789 — ссылка" as NSString).draw(at: NSPoint(x: 50, y: 205 + i * 42),
        withAttributes: [.font: NSFont.systemFont(ofSize: i % 2 == 0 ? 13 : 16), .foregroundColor: c])
      c.setFill(); NSRect(x: 1300, y: 200 + i * 43, width: 1200, height: 43).fill()
      ("Белый текст на цветном: кнопка меню 0123456789" as NSString).draw(at: NSPoint(x: 1310, y: 210 + i * 43),
        withAttributes: [.font: NSFont.systemFont(ofSize: i % 2 == 0 ? 13 : 16), .foregroundColor: NSColor.white])
    }
    NSColor.white.setFill(); NSRect(x: 40, y: 500, width: 1200, height: 200).fill()
    for i in 0..<60 {
      colors[i % colors.count].setFill()
      NSRect(x: 50 + i * 19, y: 510, width: 1 + i % 2, height: 180).fill()
    }
    for x in 0..<1200 {
      let t = CGFloat(x) / 1199
      NSColor(srgbRed: 1 - t, green: 0.2, blue: t, alpha: 1).setFill(); NSRect(x: 1300 + x, y: 500, width: 1, height: 100).fill()
      NSColor(srgbRed: t, green: t * 0.6, blue: 0.1, alpha: 1).setFill(); NSRect(x: 1300 + x, y: 600, width: 1, height: 100).fill()
    }
    NSColor.white.setFill(); NSRect(x: 40, y: 740, width: 1200, height: 200).fill()
    for i in 0..<5 {
      ("Обычный текст: Second screen for MacBook — второй монитор по Wi‑Fi, 0123456789" as NSString).draw(at: NSPoint(x: 50, y: 745 + i * 38),
        withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(11 + i * 2)), .foregroundColor: NSColor.black])
    }
  }
}

final class Grab: NSObject, SCStreamOutput {
  var frame: CVPixelBuffer?
  func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, frame == nil,
          let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
          att[.status] as? Int == SCFrameStatus.complete.rawValue, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
    frame = pb
  }
}

// NV12 → RGB по BT.709; full — полный диапазон; bilinear — цвет между соседними отсчётами, иначе — тот же на 2×2
func toRGB(_ pb: CVPixelBuffer, full: Bool, bilinear: Bool) -> [UInt8] {
  CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
  let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
  let ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), ruv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
  var out = [UInt8](repeating: 0, count: W * H * 3)
  func c(_ px: Int, _ py: Int, _ k: Int) -> Double {
    let x = min(max(px, 0), W / 2 - 1), yy = min(max(py, 0), H / 2 - 1)
    return Double(uv[yy * ruv + x * 2 + k])
  }
  for j in 0..<H {
    for i in 0..<W {
      var cb: Double, cr: Double
      if bilinear {   // отсчёт цвета — в середине 2×2
        let fx = (Double(i) - 0.5) / 2, fy = (Double(j) - 0.5) / 2
        let x0 = Int(floor(fx)), y0 = Int(floor(fy)), ax = fx - Double(x0), ay = fy - Double(y0)
        func lerp(_ k: Int) -> Double {
          (c(x0, y0, k) * (1 - ax) + c(x0 + 1, y0, k) * ax) * (1 - ay) + (c(x0, y0 + 1, k) * (1 - ax) + c(x0 + 1, y0 + 1, k) * ax) * ay
        }
        cb = lerp(0); cr = lerp(1)
      } else { cb = c(i / 2, j / 2, 0); cr = c(i / 2, j / 2, 1) }
      let Y = Double(y[j * ry + i])
      let (yl, cl): (Double, Double) = full ? (Y / 255, 255) : ((Y - 16) / 219, 224)
      let pb_ = (cb - 128) / cl, pr = (cr - 128) / cl
      let r = yl + 1.5748 * pr, g = yl - 0.1873 * pb_ - 0.4681 * pr, b = yl + 1.8556 * pb_
      let o = (j * W + i) * 3
      out[o] = UInt8(max(0, min(255, (r * 255).rounded())))
      out[o + 1] = UInt8(max(0, min(255, (g * 255).rounded())))
      out[o + 2] = UInt8(max(0, min(255, (b * 255).rounded())))
    }
  }
  return out
}

func bgraRGB(_ pb: CVPixelBuffer) -> [UInt8] {
  CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self), r = CVPixelBufferGetBytesPerRow(pb)
  var out = [UInt8](repeating: 0, count: W * H * 3)
  for j in 0..<H { for i in 0..<W { let s = j * r + i * 4, o = (j * W + i) * 3; out[o] = p[s + 2]; out[o + 1] = p[s + 1]; out[o + 2] = p[s] } }
  return out
}

func stats(_ a: [UInt8], _ b: [UInt8], _ z: CGRect) -> String {
  var sse = 0.0, n = 0.0, maxd = 0, big = 0
  for j in Int(z.minY)..<Int(z.maxY) { for i in Int(z.minX)..<Int(z.maxX) {
    var pix = 0
    for k in 0..<3 { let d = abs(Int(a[(j * W + i) * 3 + k]) - Int(b[(j * W + i) * 3 + k])); sse += Double(d * d); n += 1; maxd = max(maxd, d); pix = max(pix, d) }
    if pix > 16 { big += 1 }
  } }
  let p = sse == 0 ? 99 : 10 * log10(255 * 255 * n / sse)
  return String(format: "PSNR %5.1f дБ, наибольшая разница %3d, точек с разницей > 16 — %.2f %%", p, maxd, Double(big) * 300 / n)
}

func grayLevels(_ a: [UInt8]) -> (Int, Int) {   // сколько разных уровней на лестнице и наибольшая ошибка уровня
  var levels = Set<Int>(), worst = 0
  for v in 0..<256 { let o = (130 * W + v * 10 + 5) * 3; levels.insert(Int(a[o + 1])); worst = max(worst, abs(Int(a[o + 1]) - v)) }
  return (levels.count, worst)
}

func savePNG(_ rgbs: [[UInt8]], _ z: CGRect, scale: Int, path: String) {
  let w = Int(z.width), h = Int(z.height), gap = 6, totalW = (w * scale + gap) * rgbs.count
  var buf = [UInt8](repeating: 128, count: totalW * h * scale * 4)
  for (n, rgb) in rgbs.enumerated() { for j in 0..<(h * scale) { for i in 0..<(w * scale) {
    let s = ((Int(z.minY) + j / scale) * W + Int(z.minX) + i / scale) * 3, o = (j * totalW + n * (w * scale + gap) + i) * 4
    buf[o] = rgb[s]; buf[o + 1] = rgb[s + 1]; buf[o + 2] = rgb[s + 2]; buf[o + 3] = 255
  } } }
  let ctx = CGContext(data: &buf, width: totalW, height: h * scale, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var window: NSWindow?
var streams: [SCStream] = []
let grabs = [Grab(), Grab(), Grab()]   // BGRA, NV12 узкий, NV12 полный

DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
  guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID }) else {
    print("экран не найден"); exit(1)
  }
  let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
  w.setFrame(screen.frame, display: true)
  w.contentView = Pic(frame: NSRect(origin: .zero, size: screen.frame.size))
  w.orderFrontRegardless()
  window = w
  DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
      guard let d = content?.displays.first(where: { $0.displayID == displayID }) else { print("SCDisplay не найден"); exit(1) }
      let fmts: [OSType] = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
      for (i, f) in fmts.enumerated() {
        let cfg = SCStreamConfiguration()
        cfg.width = W; cfg.height = H; cfg.pixelFormat = f; cfg.showsCursor = false
        if f != kCVPixelFormatType_32BGRA { cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2 }
        cfg.colorSpaceName = CGColorSpace.sRGB
        let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: nil)
        try! s.addStreamOutput(grabs[i], type: .screen, sampleHandlerQueue: DispatchQueue(label: "g\(i)"))
        s.startCapture { e in if let e { print("захват:", e); exit(1) } }
        streams.append(s)
      }
    }
  }
}

DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
  guard let a = grabs[0].frame, let l = grabs[1].frame, let f = grabs[2].frame else { print("кадры не пойманы"); exit(1) }
  let cable = bgraRGB(a)
  let variants: [(String, [UInt8])] = [
    ("узкий 16–235, цвет 2×2 (ближайший)", toRGB(l, full: false, bilinear: false)),
    ("узкий 16–235, цвет билинейно", toRGB(l, full: false, bilinear: true)),
    ("полный 0–255, цвет билинейно", toRGB(f, full: true, bilinear: true)),
  ]
  let gc = grayLevels(cable)
  print("кабель (BGRA): серая лестница — уровней \(gc.0) из 256")
  for (name, v) in variants {
    let g = grayLevels(v)
    print("== \(name): серая лестница — уровней \(g.0) из 256, наибольшая ошибка уровня \(g.1)")
    for z in zones { print("   \(z.name.padding(toLength: 26, withPad: " ", startingAt: 0)) \(stats(cable, v, z.rect))") }
  }
  if let dir = outDir {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    savePNG([cable, variants[1].1, variants[2].1], CGRect(x: 40, y: 200, width: 300, height: 90), scale: 4, path: dir + "/color-text.png")
    savePNG([cable, variants[1].1, variants[2].1], CGRect(x: 1300, y: 200, width: 300, height: 90), scale: 4, path: dir + "/white-on-color.png")
    print("картинки (кабель | узкий | полный, ×4): \(dir)/color-text.png, \(dir)/white-on-color.png")
  }
  exit(0)
}
app.run()

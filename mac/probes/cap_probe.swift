// Пробник захвата: виртуальный дисплей + окно на нём, которое каждое обновление рисует номер кадра
// двоичным кодом (32 квадрата 16×16 у левого края, 200 пикселей от верха), + ScreenCaptureKit на этот дисплей.
// Номер читается из пикселей пойманного кадра (яркость NV12) — видно каждый кадр: когда нарисован,
// когда пойман, какие пропали, какие повторились.
//   cap_probe [секунд] [hidpi] [still] [csv=файл]
//   still — рисовать только метку (почти весь кадр неподвижен), иначе по кадру едет широкая полоса.
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo

let args = CommandLine.arguments
let seconds = args.compactMap { Double($0) }.first ?? 5
let hidpi = args.contains("hidpi")
let still = args.contains("still")
let csvPath = args.first { $0.hasPrefix("csv=") }.map { String($0.dropFirst(4)) }
let rate = 74.964
let markBits = 32, markCell = 16, markY = 200   // метка — ниже строки меню (она есть и на этом дисплее)

var tb = mach_timebase_info(); mach_timebase_info(&tb)
func ms(_ a: UInt64, _ b: UInt64) -> Double { (Double(a) - Double(b)) * Double(tb.numer) / Double(tb.denom) / 1e6 }

// --- виртуальный дисплей
let desc = CGVirtualDisplayDescriptor()
desc.name = "PopkaDisplay probe"; desc.vendorID = 0x504B; desc.productID = 2; desc.serialNum = 2
desc.maxPixelsWide = 3840; desc.maxPixelsHigh = 2160
desc.sizeInMillimeters = CGSize(width: 597, height: 336)
desc.queue = DispatchQueue(label: "vd")
guard let vd = CGVirtualDisplay(descriptor: desc) else { print("дисплей не создан"); exit(1) }
let vs = CGVirtualDisplaySettings()
vs.hiDPI = hidpi ? 1 : 0
vs.modes = [CGVirtualDisplayMode(width: hidpi ? 1920 : 2560, height: hidpi ? 1080 : 1440, refreshRate: rate)]
_ = vd.apply(vs)
let displayID = vd.displayID

// --- что нарисовано: номер → время рисования
final class Log: @unchecked Sendable {
  let lock = NSLock()
  var drawn = [UInt32: UInt64]()
  var got: [(id: UInt32, arrive: UInt64, display: UInt64, status: Int, dirty: Int)] = []
  var idle = 0, other = 0
}
let log = Log()

final class MarkView: NSView {
  var n: UInt32 = 0
  var barX: CGFloat = 0
  override var isFlipped: Bool { true }
  override func draw(_ r: NSRect) {
    let t = mach_absolute_time()
    NSColor(white: 0.5, alpha: 1).setFill(); bounds.fill()
    if !still {
      NSColor.white.setFill(); NSRect(x: barX, y: 0, width: 300, height: bounds.height).fill()
    }
    let cell = CGFloat(markCell) / (window?.backingScaleFactor ?? 1)
    for b in 0..<markBits {
      ((n >> UInt32(b)) & 1 == 1 ? NSColor.white : NSColor.black).setFill()
      NSRect(x: CGFloat(b) * cell, y: CGFloat(markY) / (window?.backingScaleFactor ?? 1), width: cell, height: cell).fill()
    }
    log.lock.lock(); log.drawn[n] = t; log.lock.unlock()
  }
  @objc func tick(_ l: CADisplayLink) {
    n &+= 1
    barX = (barX + 23).truncatingRemainder(dividingBy: max(bounds.width - 300, 1))
    if still { setNeedsDisplay(NSRect(x: 0, y: CGFloat(markY), width: CGFloat(markBits * markCell), height: CGFloat(markCell))) } else { needsDisplay = true }
  }
}

// --- приём кадров
final class Sink: NSObject, SCStreamOutput, SCStreamDelegate {
  func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    let arrive = mach_absolute_time()
    guard type == .screen,
          let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
          let st = att[.status] as? Int else { return }
    if st != SCFrameStatus.complete.rawValue {
      log.lock.lock(); if st == SCFrameStatus.idle.rawValue { log.idle += 1 } else { log.other += 1 }; log.lock.unlock(); return
    }
    guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
    let display = (att[.displayTime] as? UInt64) ?? 0
    let dirty = (att[.dirtyRects] as? [Any])?.count ?? -1
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let scale = Double(CVPixelBufferGetWidth(pb)) / Double(CGDisplayPixelsWide(displayID) * (hidpi ? 2 : 1))
    var id: UInt32 = 0
    for b in 0..<markBits {
      let cx = Int((Double(b * markCell) + Double(markCell) / 2) * scale), cy = Int((Double(markY) + Double(markCell) / 2) * scale)
      if y[cy * bpr + cx] > 128 { id |= 1 << UInt32(b) }
    }
    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    log.lock.lock(); log.got.append((id, arrive, display, st, dirty)); log.lock.unlock()
  }
  func stream(_ s: SCStream, didStopWithError e: Error) { print("захват остановлен:", e) }
}
let sink = Sink()
var stream: SCStream?

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var window: NSWindow?
var view: MarkView?

DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
  guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID }) else {
    print("экран дисплея не найден"); exit(1)
  }
  let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
  w.setFrame(screen.frame, display: true)
  let v = MarkView(frame: NSRect(origin: .zero, size: screen.frame.size))
  w.contentView = v; w.isOpaque = true; w.level = .normal
  w.orderFrontRegardless()
  window = w; view = v
  let dl = v.displayLink(target: v, selector: #selector(MarkView.tick(_:)))
  dl.add(to: .main, forMode: .common)

  SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, err in
    guard let d = content?.displays.first(where: { $0.displayID == displayID }) else { print("SCDisplay не найден:", err as Any); exit(1) }
    let cfg = SCStreamConfiguration()
    cfg.width = 2560; cfg.height = 1440   // в Retina — ужать 3840×2160 до 2560×1440
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    cfg.colorSpaceName = CGColorSpace.sRGB
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: 240)
    cfg.queueDepth = 4
    cfg.showsCursor = false
    let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: sink)
    try! s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cap", qos: .userInteractive))
    s.startCapture { e in if let e { print("startCapture:", e); exit(1) } }
    stream = s
  }
}

DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + seconds) {
  stream?.stopCapture()
  log.lock.lock(); let got = log.got; let drawn = log.drawn; let idle = log.idle; let other = log.other; log.lock.unlock()
  let skip = got.count / 10   // разгон — не в счёт
  let g = Array(got.dropFirst(skip))
  guard g.count > 2 else { print("кадров нет: complete \(got.count), idle \(idle), прочих \(other)"); exit(1) }
  func stats(_ a: [Double]) -> String {
    let s = a.sorted(); guard !s.isEmpty else { return "—" }
    return String(format: "медиана %.2f / 95%% %.2f / макс %.2f мс", s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!)
  }
  let fromDraw = g.compactMap { f in drawn[f.id].map { ms(f.arrive, $0) } }
  let fromDisplay = g.filter { $0.display > 0 }.map { ms($0.arrive, $0.display) }
  let dur = ms(g.last!.arrive, g.first!.arrive) / 1000
  let ids = g.map { $0.id }
  var lost = 0, dup = 0
  for (a, b) in zip(ids, ids.dropFirst()) { if b == a { dup += 1 } else if b > a { lost += Int(b - a - 1) } }
  let steps = zip(g.dropFirst(), g).map { ms($0.arrive, $1.arrive) }
  print(String(format: "режим: %@, %@; кадров %d за %.2f с = %.2f к/с; простоев (idle) %d, прочих %d", hidpi ? "Retina 1920×1080 → 2560×1440" : "2560×1440", still ? "меняется только метка" : "едет полоса", g.count, dur, Double(g.count - 1) / dur, idle, other))
  print("пропущено номеров:", lost, " повторов:", dup, " нарисовано всего:", drawn.count)
  print("нарисовано → пойман:", stats(fromDraw))
  print("показан (displayTime) → пойман:", stats(fromDisplay))
  print("шаг между пойманными:", stats(steps))
  print("грязных прямоугольников в кадре, медиана:", g.map { $0.dirty }.sorted()[g.count / 2])
  if let p = csvPath {
    var s = "id,drawn_ms,arrive_ms,display_ms,dirty\n"
    let t0 = g.first!.arrive
    for f in g { s += String(format: "%u,%.3f,%.3f,%.3f,%d\n", f.id, drawn[f.id].map { ms($0, t0) } ?? .nan, ms(f.arrive, t0), f.display > 0 ? ms(f.display, t0) : .nan, f.dirty) }
    try? s.write(toFile: p, atomically: true, encoding: .utf8)
    print("записано:", p)
  }
  exit(0)
}
app.run()

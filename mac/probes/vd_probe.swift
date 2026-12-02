// Пробник виртуального дисплея: создать, посмотреть, что о нём думает macOS, и убрать.
//   vd_probe [hidpi] [частота] [секунд] [mode=WxH …] [serial=N] [mm=WxH] [max=WxH]
//   mode — свои режимы (первый — текущий); serial — номер дисплея (два пробника сразу — разные); mm — размер, мм.
//   Планшет 10,5" 2560×1600: vd_probe hidpi 60 mode=1280x800 mode=1440x900 serial=2 mm=226x141
// Сборка — tools/probe vd_probe.
import Foundation
import CoreGraphics
import CoreVideo

let args = CommandLine.arguments
let hidpi = args.contains("hidpi")
let rate = args.compactMap { Double($0) }.first { $0 > 10 } ?? 74.964
let seconds = args.compactMap { Double($0) }.first { $0 <= 30 } ?? 3
func pair(_ key: String) -> [(Int, Int)] {
  args.filter { $0.hasPrefix(key + "=") }.compactMap { a in
    let p = a.dropFirst(key.count + 1).split(separator: "x"); guard p.count == 2, let w = Int(p[0]), let h = Int(p[1]) else { return nil }; return (w, h)
  }
}
let customModes = pair("mode")
let serial = args.first { $0.hasPrefix("serial=") }.flatMap { UInt32($0.dropFirst(7)) } ?? 1
let mm = pair("mm").first ?? (597, 336)
let maxPx = pair("max").first ?? (3840, 2160)

let desc = CGVirtualDisplayDescriptor()
desc.name = "PopkaDisplay"
desc.vendorID = 0x504B   // «PK»
desc.productID = 0x0001
desc.serialNum = serial
desc.maxPixelsWide = UInt32(maxPx.0)
desc.maxPixelsHigh = UInt32(maxPx.1)
desc.sizeInMillimeters = CGSize(width: mm.0, height: mm.1)   // по умолчанию 27", 16:9
desc.queue = DispatchQueue(label: "vd")
desc.terminationHandler = { _, _ in print("terminationHandler: дисплей убран системой") }

guard let vd = CGVirtualDisplay(descriptor: desc) else { print("дисплей не создан"); exit(1) }
let settings = CGVirtualDisplaySettings()
settings.hiDPI = hidpi ? 1 : 0
settings.modes = !customModes.isEmpty ? customModes.map { CGVirtualDisplayMode(width: UInt32($0.0), height: UInt32($0.1), refreshRate: rate) }
  : hidpi
  ? [CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: rate),
     CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: rate)]
  : [CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: rate),
     CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: rate)]
if let r = args.first(where: { $0.hasPrefix("rot=") }).flatMap({ UInt32($0.dropFirst(4)) }) { settings.rotation = r }   // поворот
print("applySettings:", vd.apply(settings), "hiDPI:", vd.hiDPI, "id:", vd.displayID)

Thread.sleep(forTimeInterval: 1.0)
let id = vd.displayID
var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
CGGetActiveDisplayList(16, &ids, &n)
print("активные дисплеи:", ids.prefix(Int(n)).map { "\($0)\($0 == id ? "*" : "")" }.joined(separator: " "))
print("границы:", CGDisplayBounds(id), "мм:", CGDisplayScreenSize(id))
print("поворот (CGDisplayRotation):", CGDisplayRotation(id))
if let m = CGDisplayCopyDisplayMode(id) {
  print(String(format: "текущий режим: %d×%d точек, %d×%d пикселей, %.4f Гц", m.width, m.height, m.pixelWidth, m.pixelHeight, m.refreshRate))
}
let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
for m in (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? [] {
  print(String(format: "  режим: %d×%d точек, %d×%d пикселей, %.4f Гц%@", m.width, m.height, m.pixelWidth, m.pixelHeight, m.refreshRate, m.isUsableForDesktopGUI() ? "" : " (не для стола)"))
}
var link: CVDisplayLink?
CVDisplayLinkCreateWithCGDisplay(id, &link)
if let l = link {
  let p = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(l)
  if p.timeValue > 0 { print(String(format: "CVDisplayLink: период %lld/%d = %.4f мс (%.4f Гц)", p.timeValue, p.timeScale, Double(p.timeValue) / Double(p.timeScale) * 1000, Double(p.timeScale) / Double(p.timeValue))) }
  // реальные такты: 120 обновлений
  final class Box { var t = [UInt64]() }
  let box = Box()
  CVDisplayLinkSetOutputHandler(l) { _, now, _, _, _ in box.t.append(now.pointee.hostTime); return kCVReturnSuccess }
  CVDisplayLinkStart(l)
  Thread.sleep(forTimeInterval: 1.7)
  CVDisplayLinkStop(l)
  var tb = mach_timebase_info(); mach_timebase_info(&tb)
  let d = zip(box.t.dropFirst(), box.t).map { Double($0 - $1) * Double(tb.numer) / Double(tb.denom) / 1e6 }.sorted()
  if !d.isEmpty { print(String(format: "такты CVDisplayLink: %d, шаг медиана %.4f мс, мин %.4f, макс %.4f", d.count, d[d.count/2], d.first!, d.last!)) }
}
Thread.sleep(forTimeInterval: max(0, seconds - 2.7))
print("готово, дисплей уходит")

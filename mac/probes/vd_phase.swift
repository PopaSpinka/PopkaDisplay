// Фаза тактов виртуального дисплея: от чего она зависит и можно ли её ставить.
//   vd_phase — 5 раз создать дисплей и посмотреть фазу относительно момента создания; потом на одном дисплее
//   5 раз повторить apply() с тем же режимом и посмотреть, сдвигается ли фаза и сколько раз macOS
//   перестраивает дисплеи (CGDisplayRegisterReconfigurationCallback).
import CoreGraphics
import CoreVideo
import Foundation

let rate = 74.964
let T = 1e9 / rate   // нс
var tb = mach_timebase_info(); mach_timebase_info(&tb)
func ns(_ m: UInt64) -> Double { Double(m) * Double(tb.numer) / Double(tb.denom) }
func now() -> Double { ns(mach_absolute_time()) }

final class Box: @unchecked Sendable { let lock = NSLock(); var t = [Double]() }
var reconfig = 0
CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
  if !flags.contains(.beginConfigurationFlag) { reconfig += 1 }
}, nil)

func makeDisplay() -> CGVirtualDisplay {
  let d = CGVirtualDisplayDescriptor()
  d.name = "PopkaDisplay phase"; d.vendorID = 0x504B; d.productID = 3; d.serialNum = 3
  d.maxPixelsWide = 2560; d.maxPixelsHigh = 1440; d.sizeInMillimeters = CGSize(width: 700, height: 390)
  d.queue = DispatchQueue(label: "vd")
  return CGVirtualDisplay(descriptor: d)!
}
func settings() -> CGVirtualDisplaySettings {
  let s = CGVirtualDisplaySettings(); s.hiDPI = 0
  s.modes = [CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: rate)]; return s
}
/// Такты (время вывода кадра) за `sec` секунд.
func vsyncs(_ id: CGDirectDisplayID, sec: Double) -> [Double] {
  var link: CVDisplayLink?
  CVDisplayLinkCreateWithCGDisplay(id, &link)
  let box = Box()
  CVDisplayLinkSetOutputHandler(link!) { _, _, out, _, _ in
    let t = ns(out.pointee.hostTime); box.lock.lock(); box.t.append(t); box.lock.unlock(); return kCVReturnSuccess
  }
  CVDisplayLinkStart(link!)
  Thread.sleep(forTimeInterval: sec)
  CVDisplayLinkStop(link!)
  return box.t
}
/// Фаза тактов относительно момента t0: средняя (по кругу) доля периода, мс; и разброс.
func phase(_ v: [Double], from t0: Double) -> (Double, Double) {
  var sx = 0.0, sy = 0.0
  let ph = v.map { ($0 - t0).truncatingRemainder(dividingBy: T) / T * 2 * .pi }
  for a in ph { sx += cos(a); sy += sin(a) }
  var m = atan2(sy, sx); if m < 0 { m += 2 * .pi }
  let spread = ph.map { a -> Double in var d = abs(a - m); if d > .pi { d = 2 * .pi - d }; return d }.max() ?? 0
  return (m / (2 * .pi) * T / 1e6, spread / (2 * .pi) * T / 1e6)
}

print(String(format: "период %.4f мс", T / 1e6))
print("— создание дисплея: фаза тактов относительно момента создания")
for i in 0..<5 {
  let t0 = now()
  let vd = makeDisplay(); _ = vd.apply(settings())
  let v = vsyncs(vd.displayID, sec: 1.0)
  let (p, s) = phase(v, from: t0)
  print(String(format: "  #%d: фаза %.2f мс (разброс ±%.2f), абсолютная %.2f мс, тактов %d", i, p, s, phase(v, from: 0).0, v.count))
  _ = vd   // дисплей уходит в конце итерации
  Thread.sleep(forTimeInterval: 0.5)
}
print("— один дисплей, apply() того же режима: сдвигается ли фаза")
let vd = makeDisplay(); _ = vd.apply(settings())
Thread.sleep(forTimeInterval: 1)
let ref = now()
var v = vsyncs(vd.displayID, sec: 1.0)
print(String(format: "  до: фаза %.2f мс (±%.2f)", phase(v, from: ref).0, phase(v, from: ref).1))
for i in 0..<5 {
  reconfig = 0
  let t0 = now()
  _ = vd.apply(settings())
  v = vsyncs(vd.displayID, sec: 1.0)
  let a = phase(v, from: ref), b = phase(v, from: t0)
  print(String(format: "  apply #%d: фаза от начала %.2f мс (±%.2f), от момента apply %.2f мс; перестроек дисплеев %d", i, a.0, a.1, b.0, reconfig))
}
print("— тот же дисплей, частота чуть выше на 0,3 с (сдвиг фазы плавно?)")
let ref2 = now()
v = vsyncs(vd.displayID, sec: 0.6)
print(String(format: "  до: фаза %.2f мс", phase(v, from: ref2).0))
reconfig = 0
let fast = CGVirtualDisplaySettings(); fast.hiDPI = 0
fast.modes = [CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: rate * 1.02)]
_ = vd.apply(fast)
Thread.sleep(forTimeInterval: 0.3)
_ = vd.apply(settings())
v = vsyncs(vd.displayID, sec: 1.0)
print(String(format: "  после: фаза %.2f мс (±%.2f); перестроек дисплеев %d", phase(v, from: ref2).0, phase(v, from: ref2).1, reconfig))

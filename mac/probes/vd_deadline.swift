// Скрытая настройка виртуального дисплея refreshDeadline: что она делает с моментом сборки кадра.
// Для каждого значения: дисплей, окно с движением, захват — фаза прихода кадров и displayTime относительно
// тактов дисплея (CVDisplayLink), и «фора» (displayTime − приход).
//   vd_deadline [значения…]   (по умолчанию 0 0.002 0.005 0.008 0.011)
import AppKit
import CoreVideo
import ScreenCaptureKit

let rate = 74.964, T = 1e9 / rate
var tb = mach_timebase_info(); mach_timebase_info(&tb)
func ns(_ m: UInt64) -> Double { Double(m) * Double(tb.numer) / Double(tb.denom) }
let values = CommandLine.arguments.dropFirst().compactMap(Double.init)
let list = values.isEmpty ? [0, 0.002, 0.005, 0.008, 0.011] : values

final class Sink: NSObject, SCStreamOutput, @unchecked Sendable {
  let lock = NSLock(); var arr = [Double](), disp = [Double]()
  func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    let a = ns(mach_absolute_time())
    guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
          (info[.status] as? Int) == SCFrameStatus.complete.rawValue, let d = info[.displayTime] as? UInt64 else { return }
    lock.lock(); arr.append(a); disp.append(ns(d)); lock.unlock()
  }
}
final class Mover: NSView {
  var x: CGFloat = 0
  override func draw(_ r: NSRect) { NSColor.black.setFill(); bounds.fill(); NSColor.white.setFill(); NSRect(x: x, y: 0, width: 200, height: bounds.height).fill() }
  @objc func tick(_ l: CADisplayLink) { x = (x + 15).truncatingRemainder(dividingBy: 2000); needsDisplay = true }
}
func circMean(_ v: [Double], _ ref: [Double]) -> (Double, Double) {   // средний сдвиг v относительно сетки ref (мс, 0…T)
  guard let g = ref.first else { return (0, 0) }
  let ph = v.map { (($0 - g).truncatingRemainder(dividingBy: T) + T).truncatingRemainder(dividingBy: T) / T * 2 * .pi }
  var sx = 0.0, sy = 0.0; for a in ph { sx += cos(a); sy += sin(a) }
  var m = atan2(sy, sx); if m < 0 { m += 2 * .pi }
  let sp = ph.map { a -> Double in var d = abs(a - m); if d > .pi { d = 2 * .pi - d }; return d }.sorted()
  return (m / (2 * .pi) * T / 1e6, (sp.isEmpty ? 0 : sp[sp.count * 9 / 10]) / (2 * .pi) * T / 1e6)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var idx = 0
var keep: [AnyObject] = []
func runNext() {
  guard idx < list.count else { exit(0) }
  let dl = list[idx]; idx += 1
  let d = CGVirtualDisplayDescriptor()
  d.name = "PopkaDisplay deadline"; d.vendorID = 0x504B; d.productID = 4; d.serialNum = 4
  d.maxPixelsWide = 2560; d.maxPixelsHigh = 1440; d.sizeInMillimeters = CGSize(width: 700, height: 390); d.queue = DispatchQueue(label: "vd")
  let vd = CGVirtualDisplay(descriptor: d)!
  let s = CGVirtualDisplaySettings(); s.hiDPI = 0
  s.modes = [CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: rate)]
  s.refreshDeadline = dl
  _ = vd.apply(s)
  DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
    let id = vd.displayID
    guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }) else { print("нет экрана"); exit(1) }
    let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    w.setFrame(screen.frame, display: true)
    let v = Mover(frame: NSRect(origin: .zero, size: screen.frame.size)); w.contentView = v; w.orderFrontRegardless()
    v.displayLink(target: v, selector: #selector(Mover.tick(_:))).add(to: .main, forMode: .common)
    var link: CVDisplayLink?; CVDisplayLinkCreateWithCGDisplay(id, &link)
    let vs = Sink()   // такты CVDisplayLink — в arr
    CVDisplayLinkSetOutputHandler(link!) { _, _, out, _, _ in vs.lock.lock(); vs.arr.append(ns(out.pointee.hostTime)); vs.lock.unlock(); return kCVReturnSuccess }
    CVDisplayLinkStart(link!)
    let sink = Sink()
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { c, _ in
      guard let scd = c?.displays.first(where: { $0.displayID == id }) else { print("нет SCDisplay"); exit(1) }
      let cfg = SCStreamConfiguration(); cfg.width = 2560; cfg.height = 1440
      cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 240); cfg.queueDepth = 4
      let st = SCStream(filter: SCContentFilter(display: scd, excludingWindows: []), configuration: cfg, delegate: nil)
      try! st.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cap", qos: .userInteractive))
      st.startCapture { _ in }
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        st.stopCapture { _ in }
        CVDisplayLinkStop(link!)
        sink.lock.lock(); vs.lock.lock()
        let a = circMean(sink.arr, vs.arr), dt = circMean(sink.disp, vs.arr)
        let lead = zip(sink.disp, sink.arr).map { ($0 - $1) / 1e6 }.sorted()
        print(String(format: "refreshDeadline %.4f: приход кадра — через %.2f мс после такта (90%% ±%.2f), displayTime — %.2f мс от такта; фора %.2f мс; кадров %d",
                     dl, a.0, a.1, dt.0, lead.isEmpty ? 0 : lead[lead.count / 2], sink.arr.count))
        sink.lock.unlock(); vs.lock.unlock()
        w.orderOut(nil)
        keep.append(vd); keep.removeAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { runNext() }
      }
    }
  }
}
DispatchQueue.main.async { runNext() }
app.run()

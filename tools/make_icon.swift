// Значок программы: синий квадрат со скруглением, белый монитор с дугами беспроводной связи → AppIcon.icns.
//   swift tools/make_icon.swift папка.iconset (зовёт tools/app)
import AppKit

let dir = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for (px, name) in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"), (128, "128x128"), (256, "128x128@2x"),
                   (256, "256x256"), (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")] {
  let s = CGFloat(px)
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let k = s / 1024
  // поле Big Sur: 824 из 1024, по центру, скругление 185
  let body = NSBezierPath(roundedRect: NSRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k), xRadius: 185 * k, yRadius: 185 * k)
  NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1).setFill()
  body.fill()
  NSColor.white.setStroke()
  NSColor.white.withAlphaComponent(0.22).setFill()
  let mon = NSBezierPath(roundedRect: NSRect(x: 230 * k, y: 400 * k, width: 430 * k, height: 290 * k), xRadius: 42 * k, yRadius: 42 * k)
  mon.lineWidth = 46 * k
  mon.fill(); mon.stroke()
  let stand = NSBezierPath()
  stand.move(to: NSPoint(x: 360 * k, y: 300 * k)); stand.line(to: NSPoint(x: 530 * k, y: 300 * k))
  stand.lineWidth = 46 * k; stand.lineCapStyle = .round; stand.stroke()
  for r in [150.0, 72.0] {
    let a = NSBezierPath()
    a.appendArc(withCenter: NSPoint(x: 660 * k, y: 690 * k), radius: CGFloat(r) * k, startAngle: 10, endAngle: 80)
    a.lineWidth = 46 * k; a.lineCapStyle = .round; a.stroke()
  }
  NSGraphicsContext.restoreGraphicsState()
  try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(name).png"))
}

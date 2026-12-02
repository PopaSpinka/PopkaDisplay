// Проверочная картинка на виртуальном дисплее — слоями (их двигает видеочип при сборке экрана, процессор не
// рисует): так она точно успевает каждое обновление.
//   test       — по экрану едет полоса, номер кадра крупно и двоичным кодом (32 квадрата 16×16, ниже строки меню);
//   test=text  — страница текста на весь экран листается на 6 пикселей за кадр (450 в секунду) — тяжело кодеру,
//                как листание в браузере; номер кадра — так же;
//   test=mixed — как в работе: 2 с полоса едет каждый кадр, потом 4 с «набор текста» — одиночные перемены
//                через случайные 110–500 мс (номер кадра меняется только с картинкой); дважды за цикл — смена
//                всего экрана (страница текста появляется / уходит — как открылось окно), тяжёлый одиночный кадр.
import AppKit
import QuartzCore

final class TestPattern {
  private let window: NSWindow
  private let host: Host
  private var link: CADisplayLink?

  final class Host: NSView {
    var n: UInt32 = 0, ticks: UInt32 = 0, nextChange: UInt32 = 0
    var mixed = false
    let bar = CALayer(), page = CALayer(), label = CATextLayer()
    var bits: [CALayer] = []
    var pageHeight: CGFloat = 0
    override var isFlipped: Bool { true }

    @objc func tick(_ l: CADisplayLink) {
      ticks &+= 1
      if mixed {   // 450 тактов (6 с): первые 150 — движение, дальше — одиночные перемены
        let c = ticks % 450
        if c == 200 || c == 350 {   // «открылось окно» — весь экран другой
          CATransaction.begin(); CATransaction.setDisableActions(true)
          page.isHidden.toggle()
          CATransaction.commit()
          nextChange = ticks + UInt32.random(in: 8...38)
          return
        }
        if c >= 150 {
          guard ticks >= nextChange else { return }
          nextChange = ticks + UInt32.random(in: 8...38)
        }
      }
      n &+= 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if pageHeight > 0 {
        let travel = pageHeight - bounds.height
        page.frame.origin.y = -(CGFloat(n) * 6 / (window?.backingScaleFactor ?? 1)).truncatingRemainder(dividingBy: travel)
      } else {
        bar.frame.origin.x = (CGFloat(n) * 12).truncatingRemainder(dividingBy: max(bounds.width - 240, 1))
      }
      label.string = "PopkaDisplay · кадр \(n)"
      for (b, layer) in bits.enumerated() { layer.backgroundColor = ((n >> UInt32(b)) & 1) == 1 ? .white : .black }
      CATransaction.commit()
    }
  }

  /// Длинная страница текста — рисуется один раз, потом только сдвигается.
  static func makePage(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGImage? {
    let words = ["экран", "кадр", "Raspberry", "монитор", "PopkaDisplay", "сжатие", "HEVC", "пиксель", "задержка", "Wi-Fi",
                 "обновление", "74,964", "Гц", "macOS", "окно", "текст", "чётко", "ровно", "без", "рывков", "M3", "Pro"]
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: NSGraphicsContext(bitmapImageRep: rep)!.cgContext, flipped: true)   // строки сверху вниз, буквы — не вверх ногами
    let flip = NSAffineTransform(); flip.translateX(by: 0, yBy: height); flip.scaleX(by: 1, yBy: -1); flip.concat()
    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: width, height: height).fill()
    let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.1, alpha: 1)]
    let head: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 22),
                                               .foregroundColor: NSColor(calibratedRed: 0.1, green: 0.3, blue: 0.7, alpha: 1)]
    var y: CGFloat = 20, seed: UInt32 = 1, line = 0
    func rnd() -> Int { seed = seed &* 1_103_515_245 &+ 12345; return Int((seed >> 16) & 0x7fff) }
    while y < height - 30 {
      if line % 14 == 0 {
        ("Раздел \(line / 14 + 1): " + (0..<4).map { _ in words[rnd() % words.count] }.joined(separator: " ") as NSString)
          .draw(at: NSPoint(x: 60, y: y), withAttributes: head)
        y += 38
      }
      for col in 0..<2 {
        ((0..<16).map { _ in words[rnd() % words.count] }.joined(separator: " ") as NSString)
          .draw(at: NSPoint(x: 60 + CGFloat(col) * width / 2, y: y), withAttributes: body)
      }
      y += 22; line += 1
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
  }

  init?(displayID: CGDirectDisplayID, text: Bool, mixed: Bool = false) {
    guard let screen = NSScreen.screens.first(where: {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
    }) else { return nil }
    window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    window.setFrame(screen.frame, display: true)
    let size = screen.frame.size, scale = screen.backingScaleFactor
    host = Host(frame: NSRect(origin: .zero, size: size))
    host.wantsLayer = true
    let root = host.layer!
    root.backgroundColor = CGColor(red: 0.13, green: 0.14, blue: 0.18, alpha: 1)
    if mixed, let img = TestPattern.makePage(width: size.width, height: size.height, scale: scale) {
      host.page.contents = img
      host.page.frame = CGRect(origin: .zero, size: size)
      host.page.isHidden = true
      root.addSublayer(host.page)
    }
    if text, let img = TestPattern.makePage(width: size.width, height: size.height * 4, scale: scale) {
      host.page.contents = img
      host.page.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height * 4)
      host.pageHeight = size.height * 4
      root.addSublayer(host.page)
    }
    if !text {
      host.bar.backgroundColor = CGColor(red: 0.95, green: 0.55, blue: 0.2, alpha: 1)
      host.bar.frame = CGRect(x: 0, y: 0, width: 240, height: size.height)
      root.addSublayer(host.bar)
    }
    host.label.font = NSFont.monospacedSystemFont(ofSize: 64, weight: .bold)
    host.label.fontSize = 64
    host.label.foregroundColor = text ? CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1) : .white
    host.label.contentsScale = scale
    host.label.frame = CGRect(x: 60, y: 300, width: 1400, height: 90)
    root.addSublayer(host.label)
    for b in 0..<32 {
      let l = CALayer()
      l.frame = CGRect(x: CGFloat(b) * 16 / scale, y: 200 / scale, width: 16 / scale, height: 16 / scale)
      root.addSublayer(l)
      host.bits.append(l)
    }
    host.mixed = mixed
    window.contentView = host
    window.isOpaque = true
    window.isReleasedWhenClosed = false
    window.orderFrontRegardless()
    let l = host.displayLink(target: host, selector: #selector(Host.tick(_:)))
    l.add(to: .main, forMode: .common)
    link = l
  }

  /// Убрать: окно держит система, а такт — цикл событий; просто забыть картинку мало (было: кнопка «Убрать» не
  /// убирала, а с выключенным монитором окно переезжало на экран Mac и бежало там).
  func close() {
    link?.invalidate()
    link = nil
    window.orderOut(nil)
    window.close()
  }

  deinit { close() }
}

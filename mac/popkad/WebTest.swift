// Как в работе с браузером: окно со страницей на движке Safari (WebKit) на втором экране.
//   test=web mode=scroll — прокрутка «как с трекпада»: события прокрутки по 8 мс (125 в секунду, плавные, с фазами),
//                          каждые 4 с — в другую сторону; курсор на это время ставится на окно;
//   test=web mode=drag   — окно едет по кругу каждый такт дисплея, как его тащат мышью;
//   test=web mode=still  — страница просто стоит (сверка кадра Pi с Mac, чистота неподвижного текста).
// Страница — своя, без сети: заголовки, абзацы, таблица, рисунки SVG, цветные плашки.
import AppKit
import WebKit

final class WebTest: NSObject {
  private let window: NSWindow
  private let web: WKWebView
  private var link: CADisplayLink?
  private var timer: DispatchSourceTimer?
  private var savedCursor: CGPoint?
  private let screen: NSScreen
  private var t = 0.0

  init?(displayID: CGDirectDisplayID, drag: Bool, still: Bool = false) {
    guard let s = NSScreen.screens.first(where: {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
    }) else { return nil }
    screen = s
    let f = s.visibleFrame
    let size = drag ? NSSize(width: 1400, height: 900) : NSSize(width: f.width - 80, height: f.height - 80)
    window = NSWindow(contentRect: NSRect(x: f.minX + 40, y: f.minY + 40, width: size.width, height: size.height),
                      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false, screen: s)
    window.title = "PopkaDisplay — страница для прогона"
    web = WKWebView(frame: NSRect(origin: .zero, size: size))
    super.init()
    window.contentView = web
    web.loadHTMLString(WebTest.page(), baseURL: nil)
    window.orderFrontRegardless()
    if drag {
      link = window.contentView!.displayLink(target: self, selector: #selector(move(_:)))
      link?.add(to: .main, forMode: .common)
    } else if !still {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.startScroll() }   // страница успеет нарисоваться
    }
  }

  @objc private func move(_ l: CADisplayLink) {
    t += 0.03
    let f = screen.visibleFrame
    let cx = f.midX - 700, cy = f.midY - 450
    window.setFrameOrigin(NSPoint(x: cx + 500 * cos(t), y: cy + 220 * sin(t)))
  }

  private func startScroll() {
    // курсор — на середину окна (верхний левый угол — начало, как у CGWarpMouseCursorPosition)
    savedCursor = CGEvent(source: nil)?.location
    let main = NSScreen.screens[0].frame.height
    let w = window.frame
    CGWarpMouseCursorPosition(CGPoint(x: w.midX, y: main - w.midY))
    let q = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
    var i = 0
    q.schedule(deadline: .now(), repeating: .milliseconds(8))
    q.setEventHandler {
      let stroke = i % 500           // 4 с на штрих
      let dir: Int32 = (i / 500) % 2 == 0 ? -1 : 1
      let phase: Int64 = stroke == 0 ? 1 : (stroke == 499 ? 4 : 2)   // начало / идёт / конец
      let speed = Int32(6 + 10 * sin(Double(stroke) / 500 * .pi))   // разгон и торможение, до 16 точек за 8 мс
      if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dir * speed, wheel2: 0, wheel3: 0) {
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        e.post(tap: .cghidEventTap)
      }
      i += 1
    }
    q.resume()
    timer = q
  }

  func stop() {
    timer?.cancel(); timer = nil
    link?.invalidate(); link = nil
    if let p = savedCursor { CGWarpMouseCursorPosition(p) }
  }

  static func page() -> String {
    let words = ["экран", "кадр", "монитор", "сжатие", "задержка", "пиксель", "обновление", "окно", "текст", "чётко",
                 "ровно", "Малинка", "Mac", "Wi‑Fi", "картинка", "движение", "курсор", "такт", "плавно", "шрифт"]
    var seed: UInt32 = 7
    func rnd(_ n: Int) -> Int { seed = seed &* 1_103_515_245 &+ 12345; return Int((seed >> 16) & 0x7fff) % n }
    func sentence() -> String { (0..<(8 + rnd(10))).map { _ in words[rnd(words.count)] }.joined(separator: " ").capitalized + ". " }
    var body = ""
    for sec in 1...40 {
      body += "<h2>Раздел \(sec): \(sentence())</h2>"
      for _ in 0..<3 { body += "<p>" + (0..<5).map { _ in sentence() }.joined() + "</p>" }
      if sec % 3 == 0 {
        let bars = (0..<12).map { i in "<rect x='\(i * 50 + 10)' y='\(200 - 20 - rnd(160))' width='36' height='\(20 + rnd(160))' fill='hsl(\(i * 30),70%,55%)'/>" }.joined()
        body += "<svg width='640' height='200' style='background:#f3f4f8;border-radius:8px'>\(bars)</svg>"
      }
      if sec % 4 == 0 {
        body += "<table><tr><th>Участок</th><th>мс</th><th>95 %</th></tr>" + (0..<6).map { _ in
          "<tr><td>\(words[rnd(words.count)])</td><td>\(rnd(30)).\(rnd(10))</td><td>\(rnd(40)).\(rnd(10))</td></tr>" }.joined() + "</table>"
      }
      if sec % 5 == 0 { body += "<div class='band' style='background:linear-gradient(90deg,hsl(\(sec * 20),80%,60%),hsl(\(sec * 20 + 120),80%,50%))'></div>" }
    }
    return """
    <!doctype html><html><head><meta charset='utf-8'><style>
    body{font:16px -apple-system,sans-serif;max-width:980px;margin:40px auto;color:#1d1d1f;line-height:1.55}
    h2{font-size:26px;margin-top:42px;color:#123a8a} p{text-align:justify}
    table{border-collapse:collapse;margin:16px 0} td,th{border:1px solid #ccd;padding:6px 14px}
    .band{height:90px;border-radius:14px;margin:24px 0}
    </style></head><body><h1>Страница для прогона PopkaDisplay</h1>\(body)</body></html>
    """
  }
}

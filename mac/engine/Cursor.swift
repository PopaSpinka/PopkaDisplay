// Курсор отдельно от видео (этап 3). Захват идёт без курсора; положение курсора — 1000 раз в секунду, Pi
// получает его маленьким пакетом и рисует своим верхним слоем в ближайшее обновление монитора. Форма (стрелка,
// текст, рука…) — картинкой в пикселях монитора Pi, только когда сменилась; Pi держит формы у себя.
// Спрятан курсор (набор текста, видео на весь экран, NSCursor.hide) — на Pi его тоже нет, как у монитора по кабелю;
// но мышь Pi сдвинулась после этого — показать, как настоящая мышь (события программы macOS курсор не показывают).
// Курсор на мониторе Pi двигает мышь Pi — ведёт его сам Pi (CURSOR_PI): рисует своё место, без пути по сети; здесь —
// только форма и «виден» (docs/STREAM.md, «Курсор мыши Малинки»).
import AppKit
import CoreGraphics
import Foundation

final class CursorTracker: @unchecked Sendable {
  /// Виден ли курсор: CGCursorIsVisible в SDK macOS 27 помечена «No longer supported», но в CoreGraphics она есть и
  /// работает (проверено: NSCursor.hide и setHiddenUntilMouseMoves → 0) — берём через dlsym. Нет её — «виден».
  /// Вызов — 14 мкс (запрос к WindowServer), поэтому не каждую миллисекунду, а раз в 8.
  private static let cursorVisible: (@convention(c) () -> UInt32)? = {
    guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
          let p = dlsym(h, "CGCursorIsVisible") else { return nil }
    return unsafeBitCast(p, to: (@convention(c) () -> UInt32).self)
  }()

  private let link: PiLink
  private let mouse: PiMouse?
  private let displayID: CGDirectDisplayID
  private let pixelsW: Int, pixelsH: Int
  private let periodTicks: UInt64            // период тактов виртуального дисплея, тики mach
  private let lock = NSLock()
  private var map: ScreenMap?     // как стол ложится в кадр (видеоповтор — чужой экран с полосами)
  private var shape: UInt32 = 0
  private var shapes: [UInt32: (w: Int, h: Int, hotX: Int, hotY: Int, argb: [UInt8])] = [:]
  private var seq: UInt32 = 0
  private var sampled: [UInt32: UInt64] = [:]   // номер → когда снято (тики mach)
  private var stats: [(total: Double, cable: Double)] = []
  private var liveStats: [(total: Double, cable: Double)] = []
  private var shapeTimer: Timer?
  private var stopped = false

  /// Событие для журнала (macOS спрятала или показала курсор, пустая форма).
  var onNote: ((String) -> Void)?

  /// seq — с какого номера продолжать (тот же сеанс после поворота планшета: приёмник ждёт номера новее прежних).
  init(link: PiLink, mouse: PiMouse?, displayID: CGDirectDisplayID, pixelsW: Int, pixelsH: Int, periodTicks: UInt64,
       seq: UInt32 = 0) {
    self.seq = seq
    self.link = link
    self.mouse = mouse
    self.displayID = displayID
    self.pixelsW = pixelsW
    self.pixelsH = pixelsH
    self.periodTicks = periodTicks
    map = ScreenMap.of(displayID, width: pixelsW, height: pixelsH)
  }

  func start() {
    let t = Thread { [unowned self] in self.pollLoop() }
    t.qualityOfService = .userInteractive
    t.start()
    shapeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.checkShape() }
    link.onShapeNeed = { [weak self] id in self?.sendShape(id) }
    link.onCursorShown = { [weak self] seq, vblankMacNs in self?.shown(seq, vblankMacNs) }
  }

  /// Остановить; ответ — номер последнего посланного положения.
  @discardableResult func stop() -> UInt32 {
    lock.lock(); stopped = true; let s = seq; lock.unlock()
    shapeTimer?.invalidate()
    shapeTimer = nil
    return s
  }

  /// Положение: опрос раз в 1 мс; шлём, когда сменилось, и раз в 100 мс — на случай потери пакета.
  private func pollLoop() {
    var last = (x: Int.min, y: Int.min, vis: false, shape: UInt32(0), pi: false)
    var lastSent: UInt64 = 0, lastBounds: UInt64 = 0, lastVisCheck: UInt64 = 0
    var sysVisible = true, hiddenAt: UInt64 = 0
    var prevLoc = CGPoint(x: -1e9, y: -1e9), piMover = false   // последним курсор двигала мышь Pi
    while true {
      lock.lock(); let st = stopped; lock.unlock()
      if st { return }
      let tick = mach_absolute_time()
      let t = machToNs(tick)
      if t - lastBounds > 250_000_000 {   // дисплей могли переставить или включить видеоповтор в «Настройках»
        let m = ScreenMap.of(displayID, width: pixelsW, height: pixelsH)
        lock.lock(); map = m; lock.unlock()
        lastBounds = t
      }
      if t - lastVisCheck > 8_000_000 {   // спрятан ли курсор (набор текста, видео на весь экран)
        let v = (CursorTracker.cursorVisible?() ?? 1) != 0
        if v != sysVisible { onNote?("курсор: macOS \(v ? "показала" : "спрятала") курсор"); if !v { hiddenAt = t } }
        sysVisible = v
        lastVisCheck = t
      }
      let loc = CGEvent(source: nil)?.location ?? .zero
      lock.lock(); let mp = map; let sh = shape; lock.unlock()
      let inside = mp?.bounds.contains(loc) ?? false
      // кто двигал: место, куда его ставила мышь Pi, — она; иначе — трекпад или мышь Mac
      if loc != prevLoc {
        let wasPi = piMover
        piMover = mouse?.isPiTarget(loc) ?? false; prevLoc = loc
        if wasPi && !piMover { mouse?.externalMove() }   // перехватил трекпад — ход мыши Pi бросить
        MouseTrace.shared.log("cur", t, loc.x, loc.y, piMover ? 1 : 0, inside ? 1 : 0)
      }
      // вести Pi — курсор на мониторе Pi, и туда же он едет (конец пути хода: пролетает угол — не отдавать)
      let head: (p: CGPoint?, seq: UInt32) = mouse?.headNow ?? (nil, 0)
      let ahead = head.p ?? loc
      let want = inside && (mp?.bounds.contains(ahead) ?? false) && piMover && (mouse?.enabled ?? false)
      let piOwns = mouse?.claim(want) ?? false
      if piOwns != last.pi { MouseTrace.shared.log("own", t, ahead.x, ahead.y, piOwns ? 1 : 0, Int(head.seq)) }
      // Pi берёт курсор (piOwns) — с места, куда он уже едет, после пакета мыши head.seq; ведёт Mac — показанное место
      let f = mp?.toFrame(piOwns ? ahead : loc) ?? .zero
      let x = Int(f.x.rounded()), y = Int(f.y.rounded())
      let shown = sysVisible || (mouse?.movedSince(hiddenAt) ?? false)
      let vis = inside && sh != 0 && shown
      if (x, y, vis, sh, piOwns) != (last.x, last.y, last.vis, last.shape, last.pi) || t - lastSent > 100_000_000 {
        lock.lock()
        seq &+= 1
        let s = seq
        sampled[s] = tick
        if sampled.count > 4096 { sampled = sampled.filter { $0.key &+ 2048 > s } }
        lock.unlock()
        let g = mouse?.gainNow ?? (speed: 1, accel: true)
        link.sendCursor(seq: s, x: x, y: y, shape: sh, visible: vis, t: t, piOwns: piOwns, mouseSeq: piOwns ? head.seq : 0,
                        speed: g.speed, accel: g.accel, scale: mp?.scale ?? 1)
        last = (x, y, vis, sh, piOwns)
        lastSent = t
      }
      mach_wait_until(tick + 24_000)   // 1 мс
    }
  }

  /// Форма — 30 раз в секунду, только пока курсор на нашем дисплее. macOS отдала пустую (прозрачную) — после входа с
  /// экрана блокировки стрелку прячет до движения настоящей мыши, а мышь Малинки двигает её (пользователь 24.11:
  /// «видно, что двигалась, а стрелки не видно») — рисовать обычную стрелку.
  private func checkShape() {
    lock.lock(); let mp = map; lock.unlock()
    guard let mp, let loc = CGEvent(source: nil)?.location, mp.bounds.contains(loc), let c = NSCursor.currentSystem else { return }
    let scale = mp.scale   // точки стола → пиксели кадра
    guard var r = CursorTracker.render(c, scale: scale) else { return }
    let blank = !stride(from: 3, to: r.argb.count, by: 4).contains { r.argb[$0] != 0 }
    if blank, let a = CursorTracker.render(NSCursor.arrow, scale: scale) { r = a }
    if blank != blankShape { blankShape = blank; onNote?(blank ? "курсор: macOS отдала пустую форму — Малинка рисует обычную стрелку" : "курсор: форма снова от macOS") }
    var hash: UInt32 = 2_166_136_261   // FNV-1a: номер формы — по её пикселям
    for v in r.argb { hash = (hash ^ UInt32(v)) &* 16_777_619 }
    for v in [r.w, r.h, r.hotX, r.hotY] { hash = (hash ^ UInt32(truncatingIfNeeded: v)) &* 16_777_619 }
    if hash == 0 { hash = 1 }
    lock.lock()
    let changed = hash != shape
    if shapes[hash] == nil { shapes[hash] = (r.w, r.h, r.hotX, r.hotY, r.argb) }
    shape = hash
    lock.unlock()
    if changed { sendShape(hash) }
  }
  private var blankShape = false

  /// Курсор → ARGB8888 (альфа умножена) в пикселях монитора Pi, горячая точка.
  static func render(_ c: NSCursor, scale: Double) -> (argb: [UInt8], w: Int, h: Int, hotX: Int, hotY: Int)? {
    let img = c.image
    let w = max(1, Int((img.size.width * scale).rounded(.up))), h = max(1, Int((img.size.height * scale).rounded(.up)))
    guard w <= 256, h <= 256 else { return nil }
    var argb = [UInt8](repeating: 0, count: w * h * 4)
    let ok = argb.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
      else { return false }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
      img.draw(in: NSRect(x: 0, y: 0, width: w, height: h))   // ARGB8888 little-endian = B,G,R,A в памяти — как у KMS
      NSGraphicsContext.restoreGraphicsState()
      return true
    }
    guard ok else { return nil }
    return (argb, w, h, Int((c.hotSpot.x * scale).rounded()), Int((c.hotSpot.y * scale).rounded()))
  }

  private func sendShape(_ id: UInt32) {
    lock.lock(); let s = shapes[id]; lock.unlock()
    guard let s else { return }
    link.sendShape(id: id, w: s.w, h: s.h, hotX: s.hotX, hotY: s.hotY, argb: s.argb)
  }

  /// Pi показал положение seq в обновление монитора vblank (уже в часах Mac). Монитор по кабелю показал бы его со
  /// следующим тактом виртуального дисплея после снятия (сетка тактов — кратна периоду от включения Mac).
  private func shown(_ seq: UInt32, _ vblank: Double) {
    lock.lock(); defer { lock.unlock() }
    guard let tick = sampled[seq] else { return }
    let cableTick = (tick / periodTicks + 1) * periodTicks
    let s = (total: (vblank - Double(machToNs(tick))) / 1e6, cable: (vblank - Double(machToNs(cableTick))) / 1e6)
    stats.append(s)
    liveStats.append(s)
  }

  /// За последнюю секунду: строка и отставание от кабеля (медиана), если курсор двигался.
  func live() -> (text: String, cableMs: Double)? {
    lock.lock(); defer { liveStats.removeAll(); lock.unlock() }
    guard !liveStats.isEmpty else { return nil }
    let c = liveStats.map(\.cable).sorted(), t = liveStats.map(\.total).sorted()
    return (String(format: "курсор: %d показов, от движения до экрана Pi %.1f мс, позже кабеля на %.1f мс", c.count, t[t.count / 2], c[c.count / 2]),
            c[c.count / 2])
  }

  func summary() -> String {
    lock.lock(); defer { lock.unlock() }
    guard !stats.isEmpty else { return "   курсор: показов не было\n" }
    return String(format: "   курсор: %d показов; от движения до экрана Pi %@ мс; ОТСТАВАНИЕ КУРСОРА ОТ КАБЕЛЯ %@ мс\n",
                  stats.count, stat(stats.map(\.total)), stat(stats.map(\.cable)))
  }
}

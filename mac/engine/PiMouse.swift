// Мышь, подключённая к Pi, двигает курсор Mac (docs/STREAM.md, «Мышь Малинки»). Pi шлёт каждую пачку событий:
// сдвиг в отсчётах мыши, колёса в 1/120 щелчка, кнопки — нынешние. Здесь — скорость и разгон (как у мыши на Mac:
// медленно — точно, быстро — далеко), события macOS: движение (с зажатой кнопкой — перетаскивание), нажатия с двойным
// щелчком, боковые кнопки — «Назад» и «Вперёд», прокрутка строками или плавная. Настройки — PiInputSettings.
// Курсор на мониторе Pi ведёт сам Pi (docs/STREAM.md, «Курсор мыши Малинки»): тогда в пакете — готовое место
// (пиксели монитора Pi) — курсор macOS ставится туда; мышь упёрлась в край, а за ним другой экран — курсор уходит
// туда, и дальше его ведёт Mac. Отдать ли курсор Pi, решает CursorTracker (claim); Pi берёт его с конца пути хода
// (headNow) и сам досчитывает пакеты, которые Mac ещё учтёт, — без отката назад.
// Мышь без шва (docs/PHONE.md): стол телефона на мониторе Малинки, а у macOS — его место (зона, где стоял монитор,
// пока на нём был экран Mac). Курсор упёрся в край экрана Mac, а за ним зона — курсор уходит на стол телефона: дальше
// его ведёт Pi (PhoneFocus), курсор macOS прячется; Pi упёрся в край стола, а за ним экран Mac — курсор macOS встаёт
// туда и показывается. Трекпад сдвинул спрятанный курсор — он снова у Mac. Стол телефона на планшете (piLeads нет):
// Малинка про него не знает — курсор на столе ведёт сам Mac (тем же разгоном), место и кнопки — телефону и планшету.
// Ровный ход: движение и кнопки идут в macOS не по приходу пакета (по Wi-Fi пакеты приходят неровно, то по 2–3 сразу —
// перетаскиваемое окно шло мелкими разными рывками), а по часам самой мыши: 240 раз в секунду, место — между
// отчётами мыши, с задержкой «шаг мыши + разброс прихода» (docs/STREAM.md, «Ровный ход мыши»). Нужно разрешение
// «Универсальный доступ» (без него macOS события молча не пускает).
import AppKit
import ApplicationServices
import CoreGraphics

final class PiMouse: @unchecked Sendable {
  struct Msg {
    var seq: UInt32; var dx, dy, wheel, hwheel: Int; var buttons: UInt8; var tPi: UInt64
    var own = false; var x = 0, y = 0, ex = 0, ey = 0   // курсор ведёт Pi: место (1/8 пикселя) и упор в край (пиксели)
    var flags: UInt8 = 0   // флаги пакета как есть (MouseFlags в pi/rx/proto.h)
  }

  /// Событие для журнала.
  var onNote: ((String) -> Void)?

  private let queue = DispatchQueue(label: "popkad.mouse", qos: .userInteractive)
  private let src = CGEventSource(stateID: .hidSystemState)
  private var lastSeq: UInt32 = 0, haveSeq = false
  private var buttons: UInt8 = 0
  private var lastPi: UInt64 = 0
  private var lastDown: [Int: (t: UInt64, p: CGPoint, n: Int)] = [:]
  private var side: UInt8 = 0                       // боковые кнопки (биты 3, 4), когда они — «Назад» и «Вперёд»
  // Ровный ход (очередь мыши): места мыши и смены кнопок — по часам мыши (часы Mac), отдаются macOS с задержкой play
  private var path: [(t: UInt64, p: CGPoint)] = []
  private var pendingButtons: [(t: UInt64, b: UInt8)] = []
  private var queuedButtons: UInt8 = 0               // кнопки, уже поставленные в очередь (buttons — уже отданные macOS)
  private var posted: CGPoint?                       // последнее место, отданное macOS
  private var stepNs = 16e6                          // шаг отчётов мыши (сглаженный)
  private var arrivals: [Double] = []                // приход пакета после события, мс — последние 128
  private var playNs: UInt64 = 21_000_000            // задержка хода
  private var playedT: UInt64 = 0                    // до какого момента ход уже дошёл
  private var lastOwn = (Int.min, Int.min)           // прошлое место от Pi (1/8 пикселя)
  private var starved = 0, plays = 0                 // за секунду: отчётов, пришедших позже хода, / всех
  private var lineRest = (v: 0.0, h: 0.0)           // прокрутка строками: доля строки, ещё не отданная
  private var glide = (v: 0.0, h: 0.0)              // плавная прокрутка: точек, ещё не проехано
  private var glideCarry = (v: 0.0, h: 0.0)
  private var glideTimer: DispatchSourceTimer?
  private var s = PiInputSettings()
  private let lock = NSLock()
  private var lags: [Double] = []
  private var events = 0
  /// Модификаторы, зажатые на клавиатуре Pi (⌘-щелчок, ⇧-выделение).
  var flags: () -> CGEventFlags = { [] }
  /// Наш дисплей: место (точки Mac) и пикселей монитора Pi в точке; nil — дисплея ещё нет.
  var geometry: () -> ScreenMap? = { nil }

  // Общее с CursorTracker (под lock): куда мышь Pi ставила курсор (последние места — узнать «это сдвинула мышь Pi»),
  // ведёт ли курсор Pi, где кончается путь хода, когда мышь Pi двигалась и когда печатали на клавиатуре Pi (курсор,
  // спрятанный macOS на время набора, мышь Pi показывает, как настоящая).
  private var targets: [(p: CGPoint, at: UInt64)] = []
  private var piOwnsNow = false
  private var head: (p: CGPoint?, seq: UInt32) = (nil, 0)
  private var movedAt: UInt64 = 0, typedAt: UInt64 = 0, leftAt: UInt64 = 0
  private var piOwns: Bool { lock.lock(); defer { lock.unlock() }; return piOwnsNow }
  /// Отдать ли курсор Pi (want — решение CursorTracker): нет, пока курсор только что ушёл с монитора Pi на другой
  /// экран, — 150 мс (macOS ещё не сдвинула его). Проверка и запись — под одним замком: было, CursorTracker мог
  /// записать «ведёт Pi» сразу после ухода курсора, и следующий пакет мыши вернул бы курсор на край монитора Pi.
  func claim(_ want: Bool) -> Bool {
    lock.lock(); defer { lock.unlock() }
    piOwnsNow = want && nowNs() - leftAt >= 150_000_000
    return piOwnsNow
  }
  /// Куда курсор уже едет — конец пути хода (nil — пути нет: курсор там, где показан) — и номер последнего пакета
  /// мыши, учтённого в нём. Ход отстаёт от мыши на 21–26 мс: Pi берёт курсор отсюда, а пакеты новее этого номера
  /// досчитывает сам (Mac их учтёт так же). Было: Pi брал курсор с показанного места, и путь за эти мс пропадал —
  /// курсор и окно, которое тащат, откатывались назад до 107 точек, когда курсор заходил на монитор Pi.
  var headNow: (p: CGPoint?, seq: UInt32) { lock.lock(); defer { lock.unlock() }; return head }
  /// Это место курсора поставила мышь Pi (за последние 0,5 с, с точностью до точки).
  func isPiTarget(_ p: CGPoint) -> Bool {
    let now = nowNs()
    lock.lock(); defer { lock.unlock() }
    return targets.contains { now - $0.at < 500_000_000 && abs($0.p.x - p.x) < 1 && abs($0.p.y - p.y) < 1 }
  }
  /// Мышь Pi двигалась после того, как печатали (и после when) — курсор показать.
  func movedSince(_ when: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return movedAt > max(when, typedAt) }
  func typed() { lock.lock(); typedAt = nowNs(); lock.unlock() }
  /// Курсор сдвинул не наш ход (трекпад, мышь Mac): наш путь — прочь, следующее движение мыши Pi — от нынешнего места.
  /// Было: ход начинал от места, куда ставил курсор сам, и доигрывал своё — мышь Pi возвращала курсор туда, где его
  /// оставила («телепорт»).
  func externalMove() { queue.async { [self] in clearPath(); posted = nil } }
  /// Как разгоняется мышь Pi — Pi считает так же, когда ведёт курсор сам.
  var gainNow: (speed: Double, accel: Bool) { lock.lock(); defer { lock.unlock() }; return (gainSpeed, gainAccel) }
  private var gainSpeed = 1.0, gainAccel = true
  private func noteTarget(_ p: CGPoint) {
    let now = nowNs()
    lock.lock()
    targets.append((p, now))
    if targets.count > 16 { targets.removeFirst(targets.count - 16) }
    movedAt = now
    lock.unlock()
  }

  /// Мышь и клавиатура Pi управляют Mac (настройка) — читается с любой очереди.
  var enabled: Bool { lock.lock(); defer { lock.unlock() }; return enabledNow }
  private var enabledNow = true


  /// Новые настройки — со следующего события.
  func apply(_ n: PiInputSettings) {
    lock.lock(); enabledNow = n.enabled; gainSpeed = n.speedFactor; gainAccel = n.acceleration; lock.unlock()
    queue.async { [self] in
      s = n
      if !n.enabled {   // выключили — очередь прочь, зажатое отпустить
        clearPath(); pendingButtons.removeAll(); queuedButtons = 0
        if buttons != 0 { press(0) }
      }
    }
  }

  /// Есть ли право двигать курсор («Универсальный доступ»).
  static var allowed: Bool { AXIsProcessTrusted() }
  /// Спросить право: macOS покажет своё окно со ссылкой в Настройки (включает пользователь).
  static func askPermission() {
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  }

  /// Пакет от Pi; macNs — когда событие случилось на Pi, в часах Mac (nil — часы ещё не сверены).
  func handle(_ m: Msg, macNs: UInt64?) {
    queue.async { [self] in
      if haveSeq && Int32(bitPattern: m.seq &- lastSeq) <= 0 { return }   // повтор или старый
      lastSeq = m.seq; haveSeq = true
      guard s.enabled else { return }
      let now = nowNs()
      let t = macNs.map { min($0, now) } ?? now   // когда случилось — по часам мыши (в часах Mac)
      let dtNs = lastPi > 0 && m.tPi > lastPi ? m.tPi - lastPi : 0
      lastPi = m.tPi
      if dtNs > 0 && dtNs < 50_000_000 { stepNs = stepNs * 0.8 + Double(dtNs) * 0.2 }
      if macNs != nil { arrivals.append(Double(now - t) / 1e6); if arrivals.count > 128 { arrivals.removeFirst() } }
      MouseTrace.shared.log("rx", t, Double(m.x), Double(m.y), m.dx, m.dy)
      MouseTrace.shared.log("rxa", now, Double(m.own ? 1 : 0), Double(m.buttons), Int(m.seq), 0)
      if m.own && piOwns, let geo = geometry() {   // курсор ведёт Pi — его место (и доводка, когда мышь стоит)
        if (m.x, m.y) != lastOwn || m.ex != 0 || m.ey != 0 { queue(at: t, place(m, geo)); lastOwn = (m.x, m.y) }
      } else if m.dx != 0 || m.dy != 0 {
        let dtMs = dtNs > 0 ? min(max(Double(dtNs) / 1e6, 0.5), 50) : 8
        let (from, to) = target(m.dx, m.dy, dtMs: dtMs)
        queue(at: t, clampToDisplays(from: from, to: to))
      }
      var b = m.buttons
      if s.primaryRight { b = (b & ~3) | ((b & 1) << 1) | ((b & 2) >> 1) }   // для левши: левая и правая местами
      if s.sideBack {
        let sb = b & 0x18
        if sb != side { backForward(sb); side = sb }
        b &= ~0x18
      }
      if b != queuedButtons { pendingButtons.append((t, b)); queuedButtons = b; startPlay() }
      if m.wheel != 0 || m.hwheel != 0 { scroll(m.wheel, m.hwheel) }
      lock.lock()
      head = (path.last?.p, m.seq)
      events += 1
      if macNs != nil { lags.append(Double(now - t) / 1e6) }
      lock.unlock()
    }
  }

  /// За прошедшую секунду: сколько пакетов, медиана и 95 % прихода пакета (событие на Pi → Mac), задержка ровного хода,
  /// доля отчётов, пришедших позже хода (каждый такой — рывок).
  func live() -> (events: Int, lagMs: Double?, lag95: Double?, playMs: Double, starved: Double) {
    // сначала очередь, потом замок — не держа замок (очередь сама берёт его в handle; было: взаимная блокировка —
    // главный поток ждал очередь с замком в руках, очередь ждала замок, и мышь, клавиатура, курсор вставали)
    let st: (Int, Int) = queue.sync { defer { starved = 0; plays = 0 }; return (starved, plays) }
    lock.lock(); defer { events = 0; lags.removeAll(); lock.unlock() }
    let s = lags.sorted()
    return (events, s.isEmpty ? nil : s[s.count / 2], s.isEmpty ? nil : s[s.count * 95 / 100],
            Double(playNs) / 1e6, st.1 > 0 ? Double(st.0) / Double(st.1) : 0)
  }

  // MARK: движение

  /// Разгон: скорость v — отсчётов мыши в мс; медленно — 0,6 точки на отсчёт (точно), быстро — до 3. Без разгона —
  /// точка на отсчёт. Всё — на множитель скорости.
  private func gain(_ v: Double) -> Double { (s.acceleration ? min(3.0, 0.6 + 0.12 * v) : 1.0) * s.speedFactor }

  /// Ведёт Mac: откуда — от последнего места в очереди (ход ещё идёт) или от курсора (его двигал трекпад); куда — ещё
  /// не прижатое к экранам (за краем может быть стол телефона).
  private func target(_ dx: Int, _ dy: Int, dtMs: Double) -> (from: CGPoint, to: CGPoint) {
    let v = hypot(Double(dx), Double(dy)) / dtMs
    let g = gain(v)
    let from = path.last?.p ?? CGEvent(source: nil)?.location ?? .zero
    return (from, CGPoint(x: from.x + Double(dx) * g, y: from.y + Double(dy) * g))
  }

  /// Курсор ведёт Pi: место — его (пиксели монитора Pi → точки Mac). Упёрлись в край, а за ним другой экран Mac —
  /// туда (дальше курсор ведёт Mac: CursorTracker увидит его вне нашего дисплея). Упор считается от самого края:
  /// мышь Pi уже там, а место для Mac сглажено и на медленном ходу отстаёт (по расчёту — до 12 пикселей): было,
  /// курсор ждал у края, пока сглаженное догонит.
  private func place(_ m: Msg, _ geo: ScreenMap) -> CGPoint {
    let px = CGPoint(x: Double(m.x) / 8, y: Double(m.y) / 8)
    var to = geo.toPoint(px)
    if m.ex != 0 || m.ey != 0 {
      let c = geo.content
      let edge = geo.toPoint(CGPoint(x: m.ex > 0 ? c.maxX - 1 : m.ex < 0 ? c.minX : px.x,
                                     y: m.ey > 0 ? c.maxY - 1 : m.ey < 0 ? c.minY : px.y))
      let beyond = CGPoint(x: edge.x + Double(m.ex) / geo.scale, y: edge.y + Double(m.ey) / geo.scale)
      let toMac = !geo.bounds.contains(beyond) && PiMouse.displays().contains(where: { $0.contains(beyond) })
      if toMac {
        to = beyond
        lock.lock(); piOwnsNow = false; leftAt = nowNs(); lock.unlock()
        MouseTrace.shared.log("edge", nowNs(), beyond.x, beyond.y, m.ex, m.ey)
      }
    }
    return to
  }

  // MARK: ровный ход

  /// Место мыши в момент t (часы Mac) — в очередь. После паузы ход «трогается» за шаг до первого отчёта.
  private func queue(at t: UInt64, _ p: CGPoint) {
    plays += 1
    if playing && t < playedT { starved += 1 }   // отчёт пришёл, когда ход уже прошёл его время, — рывок
    if path.isEmpty || Double(t) - Double(path.last!.t) > 2.5 * stepNs {
      let start = path.last?.p ?? CGEvent(source: nil)?.location ?? p   // от нынешнего места, кто бы его ни поставил
      path = [(t > UInt64(stepNs) ? t - UInt64(stepNs) : 0, start)]
    }
    if t > path.last!.t { path.append((t, p)) } else { path[path.count - 1].p = p }
    startPlay()
  }

  // Ход — 240 раз в секунду (таймер очереди мыши). Пробовали «одно событие на кадр экрана» (CVDisplayLink): такт мог
  // встать, а ход — нет (мышь переставала работать), выигрыш не доказан — убран.
  private var playing = false
  private var timer: DispatchSourceTimer?

  private func startPlay() {
    guard !playing else { return }
    playing = true
    let tm = DispatchSource.makeTimerSource(queue: queue)
    tm.schedule(deadline: .now(), repeating: .nanoseconds(4_166_667), leeway: .microseconds(300))
    tm.setEventHandler { [weak self] in
      guard let self else { return }
      let now = nowNs()
      self.play(max(now > self.playNs ? now - self.playNs : 0, self.playedT))   // время хода назад не идёт
    }
    timer = tm
    tm.resume()
  }

  private func stopPlay() {
    playing = false
    timer?.cancel(); timer = nil
    clearPath()
  }

  /// Путь хода — прочь (и его конец для CursorTracker: курсор там, где показан).
  private func clearPath() {
    path.removeAll()
    lock.lock(); head.p = nil; lock.unlock()
  }

  /// Шаг хода (240 раз в секунду): к моменту T — кнопки, чьё время пришло (каждая — в своём месте), и место между
  /// отчётами. Задержка — шаг мыши + 95 % прихода пакетов + 1 мс (8–45 мс): к T следующий отчёт почти всегда уже
  /// пришёл. Всё отдано и 0,3 с тишины — ход спит.
  private func play(_ T: UInt64) {
    // задержка — к цели плавно, не больше 0,1 мс за шаг (было: после запуска один опоздавший пакет сразу поднял её
    // с 21 до 40 мс — время хода пошло назад, курсор дёрнулся обратно); пока пакетов мало — приход 4 мс
    let a = arrivals.sorted()
    let p95 = a.count < 20 ? 4.0 : a[a.count * 95 / 100]
    let want = min(max(stepNs / 1e6 + p95 + 1, 8), 45) * 1e6
    let cur = Double(playNs)
    playNs = UInt64(cur + max(-100_000, min(100_000, want - cur)))
    playedT = T
    while let b = pendingButtons.first, b.t <= T {
      pendingButtons.removeFirst()
      let p = position(at: b.t)
      if p != posted { post(p, 0, 0) }
      press(b.b, at: p)
    }
    if !path.isEmpty {
      let p = position(at: T)
      if posted.map({ hypot($0.x - p.x, $0.y - p.y) >= 0.05 }) ?? true {
        let prev = posted ?? p
        post(p, Int((p.x - prev.x).rounded()), Int((p.y - prev.y).rounded()))
      }
      while path.count > 2 && path[1].t <= T { path.removeFirst() }
    }
    if pendingButtons.isEmpty && (path.last.map { T > $0.t + 300_000_000 } ?? true) { stopPlay() }
  }

  private func position(at T: UInt64) -> CGPoint {
    guard let first = path.first, let last = path.last else { return posted ?? CGEvent(source: nil)?.location ?? .zero }
    if T >= last.t { return last.p }
    if T <= first.t { return first.p }
    for i in 1..<path.count where T < path[i].t {
      let a = path[i - 1], b = path[i]
      let f = b.t > a.t ? Double(T - a.t) / Double(b.t - a.t) : 1
      return CGPoint(x: a.p.x + (b.p.x - a.p.x) * f, y: a.p.y + (b.p.y - a.p.y) * f)
    }
    return last.p
  }

  private func post(_ to: CGPoint, _ dx: Int, _ dy: Int) {
    let type: CGEventType
    let button: CGMouseButton
    if buttons & 1 != 0 { type = .leftMouseDragged; button = .left }
    else if buttons & 2 != 0 { type = .rightMouseDragged; button = .right }
    else if buttons & 0x1C != 0 { type = .otherMouseDragged; button = .center }
    else { type = .mouseMoved; button = .left }
    guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: to, mouseButton: button) else { return }
    e.flags = flags()
    e.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
    e.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
    noteTarget(to)
    posted = to
    MouseTrace.shared.log("post", nowNs(), to.x, to.y, Int(buttons), 0)
    e.post(tap: .cghidEventTap)
  }

  private static func displays() -> [CGRect] {
    var n: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    CGGetActiveDisplayList(16, &ids, &n)
    return ids.prefix(Int(n)).map { CGDisplayBounds($0) }
  }

  /// Курсор — только по экранам: точка вне всех — прижать к краю экрана, где курсор был.
  private func clampToDisplays(from: CGPoint, to: CGPoint) -> CGPoint {
    let bounds = PiMouse.displays()
    if bounds.contains(where: { $0.contains(to) }) { return to }
    let b = bounds.first { $0.contains(from) } ?? bounds.first ?? .zero
    return CGPoint(x: min(max(to.x, b.minX), b.maxX - 1), y: min(max(to.y, b.minY), b.maxY - 1))
  }

  // MARK: кнопки

  private func press(_ now: UInt8, at given: CGPoint? = nil) {
    let at = given ?? CGEvent(source: nil)?.location ?? .zero
    for bit in 0..<5 {
      let mask = UInt8(1 << bit)
      guard (now ^ buttons) & mask != 0 else { continue }
      let down = now & mask != 0
      let (type, button): (CGEventType, CGMouseButton) = {
        switch bit {
        case 0: return (down ? .leftMouseDown : .leftMouseUp, .left)
        case 1: return (down ? .rightMouseDown : .rightMouseUp, .right)
        default: return (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(bit)) ?? .center)
        }
      }()
      var clicks = 1
      let t = nowNs()
      if down {   // двойной щелчок: быстро и рядом с прошлым нажатием той же кнопки
        if let p = lastDown[bit], Double(t - p.t) / 1e9 < NSEvent.doubleClickInterval, hypot(at.x - p.p.x, at.y - p.p.y) < 5 { clicks = p.n + 1 }
        lastDown[bit] = (t, at, clicks)
      } else {
        clicks = lastDown[bit]?.n ?? 1
      }
      guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: at, mouseButton: button) else { continue }
      e.flags = flags()
      e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
      if bit >= 2 { e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(bit)) }
      e.post(tap: .cghidEventTap)
    }
    buttons = now
  }

  /// Боковые кнопки — «Назад» (3) и «Вперёд» (4): ⌘[ и ⌘], их понимают Safari, Finder, Chrome, Xcode.
  private func backForward(_ now: UInt8) {
    for (mask, key) in [(UInt8(0x08), CGKeyCode(0x21)), (UInt8(0x10), CGKeyCode(0x1E))] where now & mask != 0 && side & mask == 0 {
      for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { continue }
        e.flags = flags().union(.maskCommand)
        e.post(tap: .cghidEventTap)
      }
    }
  }

  // MARK: прокрутка

  /// Строка прокрутки macOS — 10 точек (замер: событие в 1 строку несёт 10 точек). Плавная прокрутка на щелчок
  /// проезжает 4 строки, 40 точек (подобрано на глаз, не мерено) — на множитель скорости.
  private static let glidePerLine = 40.0

  /// Колёса — в щелчках (120 единиц). Строками — как обычная мышь у Mac, доли строки копятся; плавно — точками за
  /// ~130 мс с замедлением (120 раз в секунду). Направление — своё у мыши Pi: естественное или как в Windows.
  private func scroll(_ wheel: Int, _ hwheel: Int) {
    let lines = (v: Double(wheel) / 120 * s.linesPerNotch, h: Double(hwheel) / 120 * s.linesPerNotch)
    if s.smooth {
      glide.v += lines.v * PiMouse.glidePerLine
      glide.h += lines.h * PiMouse.glidePerLine
      startGlide()
      return
    }
    lineRest.v += lines.v; lineRest.h += lines.h
    let v = Int(lineRest.v), h = Int(lineRest.h)   // к нулю: доля остаётся до следующего щелчка
    lineRest.v -= Double(v); lineRest.h -= Double(h)
    if v != 0 || h != 0 { postScroll(.line, v, h) }
  }

  private func postScroll(_ units: CGScrollEventUnit, _ v: Int, _ h: Int) {
    let sign = s.natural ? -1 : 1
    guard let e = CGEvent(scrollWheelEvent2Source: src, units: units, wheelCount: 2,
                          wheel1: Int32(v * sign), wheel2: Int32(-h * sign), wheel3: 0) else { return }
    e.flags = flags()
    e.post(tap: .cghidEventTap)
  }

  private func startGlide() {
    guard glideTimer == nil else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333), leeway: .microseconds(500))
    t.setEventHandler { [weak self] in self?.glideStep() }
    glideTimer = t
    t.resume()
  }

  /// Шаг плавной прокрутки: четверть оставшегося (за 8 шагов — 90 %), целыми точками; остаток меньше точки — конец.
  private func glideStep() {
    let step = (v: glide.v * 0.25, h: glide.h * 0.25)
    glide.v -= step.v; glide.h -= step.h
    glideCarry.v += step.v; glideCarry.h += step.h
    if abs(glide.v) < 0.5 && abs(glide.h) < 0.5 {   // доехали: отдать остаток целиком
      glideCarry.v += glide.v; glideCarry.h += glide.h
      glide = (0, 0)
    }
    let v = Int(glideCarry.v.rounded()), h = Int(glideCarry.h.rounded())
    glideCarry.v -= Double(v); glideCarry.h -= Double(h)
    if v != 0 || h != 0 { postScroll(.pixel, v, h) }
    if glide == (0, 0) { glideTimer?.cancel(); glideTimer = nil; glideCarry = (0, 0) }
  }
}


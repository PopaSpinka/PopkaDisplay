// Звук монитора Малинки (docs/AUDIO.md): отсчёты float32 стерео 48 кГц (от звукового устройства PopkaDisplay или
// проверочного тона) → куски по 200 кадров, 24 бита → Pi (сообщение Audio). Кусок уходит за lead до мига, когда служба
// звука хочет его слышать: программы отдают звук порциями до 4096 кадров (85 мс) разом и заранее — пачкой на Pi он
// то переполнял очередь, то опустошал её (замер 24.11: в 7 секундах из 23 — выброс и пустота); по времени — ровно.
// Последние 256 кусков (~1 с) хранятся — для дозапроса. Запас на Pi (AudioStat, 4 раза в секунду) → подстройка часов источника: держать запас у цели — значит
// играть с темпом HDMI-часов Pi, без пересчёта на Pi.
import Foundation

final class AudioRelay: @unchecked Sendable {
  struct PiStat { var fill = 0, alsa = 0, played = 0, gaps = 0, late = 0, underruns = 0 }
  static let frames = 200, rate = 48000.0, target = 1920   // запас на Pi, к которому стремимся (как у Pi, audio.h)
  /// Задержка, которую устройство сообщает macOS в начале (кадров), пока нет замера: путь звука до монитора (запас на
  /// Pi 40 мс, буфер ALSA 15, сеть ~3) минус заранее, с каким служба звука отдаёт звук (512 кадров, 10,7 мс), минус
  /// опоздание картинки на тот же монитор (~25 мс). Дальше — по замерам (pathMs, Engine).
  static let reportedLatency: UInt32 = 1080
  /// Насколько раньше мига, когда служба звука хочет слышать кусок, он уходит на Pi.
  static let aheadMs = Double(leadNs) / 1e6

  /// Путь звука на Pi сейчас, мс: запас в очереди + буфер ALSA (nil — звука не было).
  var piPathMs: Double? {
    lock.lock(); defer { lock.unlock() }
    return last.played > 0 ? Double(last.fill + last.alsa) / 48 : nil
  }

  private let link: PiLink
  private let lock = NSLock()
  private var pending: [Float] = []
  private var pendingDue: UInt64 = 0                 // когда играть первый кадр pending (нс, 0 — не сказано)
  private var outq: [(at: UInt64, seq: UInt32, b: [UInt8])] = []   // куски, ждущие своего мига
  private let outCond = NSCondition()
  private var closed = false
  static let leadNs: UInt64 = 10_000_000             // отдавать за 10 мс до мига (служба звука и сама отдаёт на ~10,7 мс раньше)
  private var seq: UInt32 = 0
  private var ring = [(UInt32, [UInt8])?](repeating: nil, count: 256)
  /// Поправка часов источника, ppm: плюс — источнику идти медленнее (запас на Pi растёт). Зовётся из потока связи.
  var onRate: ((Double) -> Void)?
  private(set) var ppm = 0.0
  private var integral = 0.0
  // за секунду — для журнала
  private var sent = 0, resent = 0, last = PiStat(), sum = PiStat(), stats = 0

  init(link: PiLink) {
    self.link = link
    link.onAudioNack = { [weak self] first, count in self?.resend(first, count) }
    link.onAudioStat = { [weak self] s in self?.piStat(s) }
    let t = Thread { [unowned self] in self.sendLoop() }
    t.qualityOfService = .userInteractive
    t.start()
  }

  /// Отсчёты: frames кадров стерео, чередуются левый-правый; due — когда играть первый (нс часов Mac; 0 — сразу).
  /// Любой поток, но один.
  func feed(_ p: UnsafePointer<Float>, frames: Int, due: UInt64 = 0) {
    lock.lock()
    if pending.isEmpty || due == 0 { pendingDue = due }
    pending.append(contentsOf: UnsafeBufferPointer(start: p, count: frames * 2))
    var out: [(UInt32, [UInt8])] = []
    var firstDue = pendingDue
    while pending.count >= Self.frames * 2 {
      var b = [UInt8](repeating: 0, count: Self.frames * 6)
      for i in 0..<(Self.frames * 2) {
        let v = Int32(max(-8388608, min(8388607, (pending[i] * 8388608).rounded())))
        b[i * 3] = UInt8(truncatingIfNeeded: v); b[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8); b[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
      }
      pending.removeFirst(Self.frames * 2)
      ring[Int(seq % 256)] = (seq, b)
      out.append((seq, b))
      seq &+= 1
      sent += 1
      if pendingDue != 0 { pendingDue += UInt64(Double(Self.frames) / Self.rate * 1e9) }
    }
    lock.unlock()
    outCond.lock()
    for (s, b) in out {
      outq.append((at: firstDue == 0 ? 0 : firstDue - min(firstDue, Self.leadNs), seq: s, b: b))
      if firstDue != 0 { firstDue += UInt64(Double(Self.frames) / Self.rate * 1e9) }
    }
    outCond.signal()
    outCond.unlock()
  }

  /// Куски — Pi, каждый в свой миг (а не пачкой, как их отдала служба звука).
  private func sendLoop() {
    while true {
      outCond.lock()
      while outq.isEmpty && !closed { outCond.wait() }
      if closed { outCond.unlock(); return }
      let k = outq[0]
      let now = DispatchTime.now().uptimeNanoseconds
      if k.at > now {   // ещё рано — подождать (новые куски не раньше этого: идут по порядку)
        _ = outCond.wait(until: Date(timeIntervalSinceNow: Double(k.at - now) / 1e9))
        outCond.unlock()
        continue
      }
      outq.removeFirst()
      outCond.unlock()
      link.sendAudio(seq: k.seq, frames: Self.frames, s24: k.b, retx: false)
    }
  }

  private func resend(_ first: UInt32, _ count: Int) {
    lock.lock()
    let blocks = (0..<min(count, 64)).compactMap { k -> (UInt32, [UInt8])? in
      let s = first &+ UInt32(k)
      guard let r = ring[Int(s % 256)], r.0 == s else { return nil }
      return r
    }
    resent += blocks.count
    lock.unlock()
    for (s, b) in blocks { link.sendAudio(seq: s, frames: Self.frames, s24: b, retx: true) }
  }

  /// Запас на Pi → поправка часов (ПИ-регулятор, медленный: уход часов Mac и HDMI — десятки ppm, хватает и малой
  /// поправки). Отрезки с дырами и опустошениями не в счёт: там запас качает Wi-Fi (застой, потом пачка), а не часы —
  /// иначе регулятор раскачивался (+458 ppm за 3 с, замер 24.11); ошибка — не больше ±10 мс.
  private func piStat(_ s: PiStat) {
    lock.lock()
    if s.gaps == 0 && s.underruns == 0 && s.played > 0 {
      let err = max(-480, min(480, Double(s.fill - Self.target)))
      integral = max(-150, min(150, integral + 0.002 * err))
      ppm = max(-200, min(200, 0.02 * err + integral))
    }
    let p = ppm
    last = s
    sum.gaps += s.gaps; sum.late += s.late; sum.underruns += s.underruns; sum.played += s.played
    stats += 1
    lock.unlock()
    onRate?(p)
  }

  /// Строка за секунду (и сбросить).
  func takeLine() -> String? {
    lock.lock(); defer { lock.unlock() }
    guard sent > 0 || stats > 0 else { return nil }
    let line = String(format: "звук: отдано %d кусков (дослано %d); на Pi запас %.1f мс, ALSA %.1f мс, дыр %d, поздних %d, опустошений %d; часы %+.0f ppm",
                      sent, resent, Double(last.fill) / 48, Double(last.alsa) / 48, sum.gaps, sum.late, sum.underruns, ppm)
    sent = 0; resent = 0; sum = PiStat(); stats = 0
    return line
  }

  // MARK: проверочный тон (popkad audio=tone|clicks) — источник со своими часами, подстраиваемыми, как у устройства

  private var toneThread: Thread?
  private var toneStop = false

  /// Тон hz (или щелчок 1 мс раз в секунду) с темпом часов Mac, поправленным на ppm от Pi.
  func startTone(hz: Double, clicks: Bool) {
    toneStop = false
    let t = Thread { [unowned self] in
      var n = 0.0, made = 0
      var buf = [Float](repeating: 0, count: 4800 * 2)
      let start = DispatchTime.now().uptimeNanoseconds
      var due = 0.0   // кадров положено к этому мигу (по часам с поправкой)
      var lastT = start
      while !toneStop {
        usleep(5000)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); let p = ppm; lock.unlock()
        due += Double(now - lastT) / 1e9 * Self.rate / (1 + p * 1e-6)
        lastT = now
        let k = min(4800, Int(due) - made)
        guard k > 0 else { continue }
        for i in 0..<k {
          let v: Float = clicks ? ((Int(n) % 48000) < 48 ? 0.5 : 0) : Float(0.25 * sin(2 * Double.pi * hz * n / Self.rate))
          buf[2 * i] = v; buf[2 * i + 1] = v
          n += 1
        }
        made += k
        buf.withUnsafeBufferPointer { feed($0.baseAddress!, frames: k) }
      }
    }
    t.qualityOfService = .userInteractive
    t.start()
    toneThread = t
  }

  func stop() {
    toneStop = true
    outCond.lock(); closed = true; outq.removeAll(); outCond.broadcast(); outCond.unlock()
  }
}

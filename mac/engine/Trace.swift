// Путь каждого кадра: захват → кодер → отправка (часы Mac) → собран, распакован, отдан экрану, показан (часы Pi,
// переведённые в часы Mac по пингам). Главная цифра — «отставание от кабеля»: когда Pi показал кадр минус когда
// macOS показала бы его на мониторе по кабелю (displayTime захвата).
import Foundation

final class Trace: @unchecked Sendable {
  struct Rec {
    var seq: UInt32
    var captureId: UInt32
    var displayNs, arriveNs, submitNs, encodedNs: UInt64
    var sendStart: UInt64 = 0, sendEnd: UInt64 = 0
    var bytes: Int
    var key, refresh, repeated: Bool
    var pi: PiReport?
    var piAt: UInt64 = 0
  }
  private let lock = NSLock()
  private var recs: [Rec] = []
  private var nCaptured = 0, nDropped = 0, liveCaptured = 0, liveDropped = 0, nRecover = 0
  private var total = PiLink.Counters()
  private var lastLive: UInt64 = nowNs()

  func captured() { lock.lock(); nCaptured += 1; liveCaptured += 1; lock.unlock() }
  func dropped() { lock.lock(); nDropped += 1; liveDropped += 1; lock.unlock() }
  func recoverAsked() { lock.lock(); nRecover += 1; lock.unlock() }

  /// Сжатый кадр — номер в потоке (по порядку, без дыр).
  func encoded(_ o: Encoder.Out) -> UInt32 {
    lock.lock(); defer { lock.unlock() }
    let seq = UInt32(recs.count)
    recs.append(Rec(seq: seq, captureId: o.captureId, displayNs: o.displayNs, arriveNs: o.arriveNs, submitNs: o.submitNs,
                    encodedNs: o.doneNs, bytes: o.data.count, key: o.key, refresh: o.refresh, repeated: o.repeated))
    return seq
  }
  func sent(_ seq: UInt32, _ a: UInt64, _ b: UInt64) {
    lock.lock(); recs[Int(seq)].sendStart = a; recs[Int(seq)].sendEnd = b; lock.unlock()
  }
  func report(_ r: PiReport) {
    lock.lock(); defer { lock.unlock() }
    guard Int(r.frame) < recs.count else { return }
    recs[Int(r.frame)].pi = r
    recs[Int(r.frame)].piAt = nowNs()
  }

  private struct Ms { var lead, encode, queue, send, net, decode, commit, show, total, cable: Double }
  private func ms(_ r: Rec, _ off: Double) -> Ms? {
    guard let p = r.pi, p.status == .shown, r.sendStart > 0 else { return nil }
    func mac(_ t: UInt64) -> Double { Double(t) - off }
    return Ms(lead: (Double(r.displayNs) - Double(r.arriveNs)) / 1e6,
              encode: (Double(r.encodedNs) - Double(r.submitNs)) / 1e6,
              queue: (Double(r.sendStart) - Double(r.encodedNs)) / 1e6,
              send: (Double(r.sendEnd) - Double(r.sendStart)) / 1e6,
              net: (mac(p.complete) - Double(r.sendStart)) / 1e6,
              decode: (Double(p.decoded) - Double(p.complete)) / 1e6,
              commit: (Double(p.commit) - Double(p.decoded)) / 1e6,
              show: (Double(p.shown) - Double(p.commit)) / 1e6,
              total: (mac(p.shown) - Double(r.arriveNs)) / 1e6,
              cable: (mac(p.shown) - Double(r.displayNs)) / 1e6)
  }

  /// Цифры за последнюю секунду — для панели.
  /// Путь кадра по участкам (медианы, мс): фора захвата, сжатие, отправка и сеть, распаковка, ожидание показа.
  struct Stages { var lead = 0.0, encode = 0.0, net = 0.0, decode = 0.0, wait = 0.0, cable = 0.0 }
  struct Live { var captured = 0, sent = 0, shown = 0, lost = 0; var mbps = 0.0, encodeMs = 0.0; var cableMs: Double?; var stages: Stages? }
  private(set) var lastLiveNumbers = Live()

  /// Строка цифр за последнюю секунду.
  func live(offset: Double?, link c: PiLink.Counters) -> String {
    lock.lock(); defer { lock.unlock() }
    total.nacks += c.nacks; total.retx += c.retx; total.dropped += c.dropped; total.killed += c.killed
    let now = nowNs(), from = lastLive
    lastLive = now
    var bytes = 0, sent = 0, shown = 0, other: [PiStatus: Int] = [:]
    var enc = [Double](), cable = [Double](), total = [Double](), all = [Ms]()
    for r in recs.reversed() {
      if r.sendEnd < from && r.piAt < from && r.encodedNs < from { if r.encodedNs + 2_000_000_000 < from { break } else { continue } }
      if r.sendEnd >= from { bytes += r.bytes; sent += 1; enc.append(Double(r.encodedNs - r.submitNs) / 1e6) }
      if r.piAt >= from, let p = r.pi {
        if p.status == .shown { shown += 1; if let off = offset, let m = ms(r, off) { cable.append(m.cable); total.append(m.total); all.append(m) } }
        else { other[p.status, default: 0] += 1 }
      }
    }
    let secs = Double(now - from) / 1e9
    var s = String(format: "захват %3d, сжато %3d (%5.1f Мбит/с, кодер %5.2f мс), показано %3d", liveCaptured, sent,
                   Double(bytes * 8) / secs / 1e6, enc.sorted().dropFirst(enc.count / 2).first ?? 0, shown)
    if !cable.isEmpty {
      s += String(format: "; от захвата до экрана Pi %5.1f мс, позже кабеля на %5.1f мс", total.sorted()[total.count / 2], cable.sorted()[cable.count / 2])
    }
    for (k, v) in other.sorted(by: { $0.key.rawValue < $1.key.rawValue }) { s += ", \(k.name) \(v)" }
    if liveDropped > 0 { s += ", кодер выбросил \(liveDropped)" }
    if c.nacks > 0 { s += ", дозапросов \(c.nacks) (дослано пакетов \(c.retx))" }
    if c.dropped + c.killed > 0 { s += " [порча: выброшено \(c.dropped) + кадрами \(c.killed)]" }
    lastLiveNumbers = Live(captured: liveCaptured, sent: sent, shown: shown, lost: other[.lost] ?? 0,
                           mbps: Double(bytes * 8) / secs / 1e6, encodeMs: enc.sorted().dropFirst(enc.count / 2).first ?? 0,
                           cableMs: cable.isEmpty ? nil : cable.sorted()[cable.count / 2],
                           stages: all.isEmpty ? nil : {
                             func med(_ k: (Ms) -> Double) -> Double { let v = all.map(k).sorted(); return v[v.count / 2] }
                             return Stages(lead: med { $0.lead }, encode: med { $0.encode }, net: med { $0.queue + $0.net },
                                           decode: med { $0.decode }, wait: med { $0.commit + $0.show }, cable: med { $0.cable })
                           }())
    liveCaptured = 0; liveDropped = 0
    return s
  }

  func summary(offset: (UInt64) -> Double?, keys: Int, refreshes: Int) -> String {
    lock.lock(); defer { lock.unlock() }
    guard !recs.isEmpty else { return "кадров не было" }
    var counts: [PiStatus: Int] = [:]
    var noReport = 0, keyBytes = [Double](), bytes = 0
    var m: [Ms] = []
    for r in recs {
      bytes += r.bytes
      if r.key { keyBytes.append(Double(r.bytes) / 1024) }
      guard let p = r.pi else { noReport += 1; continue }
      counts[p.status, default: 0] += 1
      if let off = offset(r.sendStart), let x = ms(r, off) { m.append(x) }
    }
    let dur = Double(recs.last!.encodedNs - recs.first!.encodedNs) / 1e9
    var s = String(format: "\n== итог: %d кадров за %.1f с (%.1f к/с), захвачено %d, кодер выбросил %d, в среднем %.1f Мбит/с\n",
                   recs.count, dur, Double(recs.count) / max(dur, 0.001), nCaptured, nDropped, Double(bytes * 8) / max(dur, 0.001) / 1e6)
    s += "   на Pi: " + counts.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.name) \($0.value)" }.joined(separator: ", ")
    if noReport > 0 { s += ", без отчёта \(noReport)" }
    s += String(format: "; опорных %d (%@ КБ)\n", keyBytes.count, keyBytes.isEmpty ? "—" : stat(keyBytes))
    let refreshBytes = recs.filter { $0.refresh && !$0.key }.map { Double($0.bytes) / 1024 }
    s += String(format: "   восстановление: просьб Pi %d, LTR-кадров %d (%@ КБ), опорных по просьбе %d; дозапросов %d, дослано пакетов %d",
                nRecover, refreshes, refreshBytes.isEmpty ? "—" : stat(refreshBytes), max(0, keys - 1), total.nacks, total.retx)
    if total.dropped + total.killed > 0 { s += "; порча: выброшено пакетов \(total.dropped), кадрами — \(total.killed)" }
    s += "\n"
    func line(_ name: String, _ k: KeyPath<Ms, Double>) -> String { String(format: "   %-44@ %@ мс\n", name as NSString, stat(m.map { $0[keyPath: k] })) }
    s += "   участок (показанные кадры)                     медиана / 95 % / худший\n"
    s += line("захват раньше показа macOS (фора)", \.lead)
    s += line("сжатие", \.encode)
    s += line("ожидание отправки", \.queue)
    s += line("отправка (темп)", \.send)
    s += line("сеть: начало отправки → собран на Pi", \.net)
    s += line("распаковка", \.decode)
    s += line("распакован → отдан экрану", \.commit)
    s += line("отдан экрану → показан (обновление)", \.show)
    s += line("ИТОГО от захвата до экрана Pi", \.total)
    s += line("ОТСТАВАНИЕ ОТ КАБЕЛЯ", \.cable)
    return s
  }

  func csv(_ path: String, offset: (UInt64) -> Double?) {
    lock.lock(); defer { lock.unlock() }
    guard let t0 = recs.first?.arriveNs else { return }
    func rel(_ t: UInt64) -> String { t == 0 ? "" : String(format: "%.3f", (Double(t) - Double(t0)) / 1e6) }
    var s = "seq,capture,key,refresh,repeated,bytes,display,arrive,submit,encoded,send_start,send_end,status,pi_first,pi_complete,pi_decoded,pi_commit,pi_shown\n"
    for r in recs {
      s += "\(r.seq),\(r.captureId),\(r.key ? 1 : 0),\(r.refresh ? 1 : 0),\(r.repeated ? 1 : 0),\(r.bytes),\(rel(r.displayNs)),\(rel(r.arriveNs)),\(rel(r.submitNs)),\(rel(r.encodedNs)),\(rel(r.sendStart)),\(rel(r.sendEnd))"
      if let p = r.pi, let off = offset(r.sendStart) {
        func pm(_ t: UInt64) -> String { t == 0 ? "" : String(format: "%.3f", (Double(t) - off - Double(t0)) / 1e6) }
        s += ",\(p.status.rawValue),\(pm(p.first)),\(pm(p.complete)),\(pm(p.decoded)),\(pm(p.commit)),\(pm(p.shown))\n"
      } else { s += ",,,,,,\n" }
    }
    try? s.write(toFile: path, atomically: true, encoding: .utf8)
    print("запись кадров:", path)
  }
}

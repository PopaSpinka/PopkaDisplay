// Запись хода курсора для разбора плавности (docs/STREAM.md, «Ровный ход мыши»): курсор macOS (1000 раз в секунду,
// кто бы его ни двигал — трекпад или мышь Pi), пакеты мыши Pi (время события по её часам, приход, сдвиг, место) и
// события, отданные macOS ровным ходом, и передачи курсора Mac ↔ Pi (own — решение Mac, edge — ушёл за край монитора
// Pi). Включается файлом trace-cursor в папке программы (в нём — сколько секунд, по умолчанию 60), пишет
// cursor-<время>.csv рядом: вид, время (нс, часы Mac), x, y, a, b.
import Foundation

final class MouseTrace: @unchecked Sendable {
  static let shared = MouseTrace()
  private let lock = NSLock()
  private var on = false
  private var until: UInt64 = 0
  private var rows: [String] = []
  private var path = ""

  var active: Bool { lock.lock(); defer { lock.unlock() }; return on }

  /// Раз в секунду: есть флажок — начать; время вышло — записать файл. Возвращает событие для журнала.
  func poll(dir: URL) -> String? {
    let flag = dir.appendingPathComponent("trace-cursor")
    lock.lock(); defer { lock.unlock() }
    if !on, let s = try? String(contentsOf: flag, encoding: .utf8) {
      try? FileManager.default.removeItem(at: flag)
      return begin(UInt64(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 60, dir: dir)
    }
    if on && nowNs() > until {
      on = false
      try? rows.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
      let n = rows.count - 1
      rows = []
      return "запись хода курсора готова: \(n) строк → \(path)"
    }
    return nil
  }

  /// Начать запись на secs секунд (флажок trace-cursor или запись кадров Engine — вместе с ней).
  func start(_ secs: UInt64, dir: URL) -> String? {
    lock.lock(); defer { lock.unlock() }
    return on ? nil : begin(secs, dir: dir)
  }

  private func begin(_ secs: UInt64, dir: URL) -> String {
    on = true
    until = nowNs() + secs * 1_000_000_000
    rows = ["kind,t,x,y,a,b"]
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    path = dir.appendingPathComponent("cursor-\(f.string(from: Date())).csv").path
    return "запись хода курсора: \(secs) с → \(path)"
  }

  func log(_ kind: String, _ t: UInt64, _ x: Double, _ y: Double, _ a: Int = 0, _ b: Int = 0) {
    lock.lock(); defer { lock.unlock() }
    guard on else { return }
    rows.append(String(format: "%@,%llu,%.3f,%.3f,%d,%d", kind, t, x, y, a, b))
  }
}

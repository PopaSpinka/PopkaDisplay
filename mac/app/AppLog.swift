// Свой журнал программы: ~/Library/Application Support/PopkaDisplay/app.log (до 1 МБ, потом начинается заново).
// Что нашёл поиск, куда подключаемся, смена состояния, ошибки — чтобы разбирать без отладчика.
import Foundation

enum AppLog {
  private static let url = PDCrypto.dir.appendingPathComponent("app.log")
  private static let queue = DispatchQueue(label: "popkad.applog")
  private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()

  static func write(_ s: String) {
    let line = "\(fmt.string(from: Date())) \(s)\n"
    queue.async {
      if let a = try? FileManager.default.attributesOfItem(atPath: url.path), (a[.size] as? Int ?? 0) > 1_000_000 {
        try? FileManager.default.removeItem(at: url)
      }
      if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
      else { try? Data(line.utf8).write(to: url) }
    }
  }
}

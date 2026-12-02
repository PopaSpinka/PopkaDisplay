// Запись первых кадров захвата — для разбора того, что видно на мониторе в первые секунды (вспышки, «свечение
// сверху» при включении, 29.11). Флажок dump-frames в папке программы (в нём — сколько секунд, по умолчанию 3): в
// начале следующего сеанса с картинкой каждый кадр захвата — яркостью 320×180 (каждая 8-я точка кадра 2560×1440), с
// отметкой времени и «отдан Pi / придержан»; файл — dump-<время>.bin, картинка из него — tools/frames_sheet.
import CoreVideo
import Foundation

final class FrameDump: @unchecked Sendable {
  static let w = 320, h = 180
  private let fh: FileHandle
  private let until: UInt64
  private let t0: UInt64
  private let q = DispatchQueue(label: "popkad.dump", qos: .utility)
  private(set) var count = 0
  let path: String

  /// Флажок есть — запись на столько секунд (флажок снимается).
  static func fromFlag(dir: URL) -> FrameDump? {
    let flag = dir.appendingPathComponent("dump-frames")
    guard let s = try? String(contentsOf: flag, encoding: .utf8) else { return nil }
    try? FileManager.default.removeItem(at: flag)
    let secs = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 3
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    return FrameDump(path: dir.appendingPathComponent("dump-\(f.string(from: Date())).bin").path, seconds: secs)
  }

  init?(path: String, seconds: Double) {
    FileManager.default.createFile(atPath: path, contents: nil)
    guard let h = FileHandle(forWritingAtPath: path) else { return nil }
    fh = h
    self.path = path
    t0 = nowNs()
    until = t0 + UInt64(seconds * 1e9)
    var head = Data("PDFD".utf8)   // заголовок: метка, ширина, высота; дальше кадры: время (нс от начала), отдан ли, яркость
    var ww = UInt16(FrameDump.w), hh = UInt16(FrameDump.h)
    head.append(Data(bytes: &ww, count: 2)); head.append(Data(bytes: &hh, count: 2))
    fh.write(head)
  }

  /// Кадр захвата (поток захвата). false — время вышло, запись закрыта.
  @discardableResult func add(_ pb: CVPixelBuffer, at t: UInt64, delivered: Bool) -> Bool {
    guard t < until else { close(); return false }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return true }
    let sw = CVPixelBufferGetWidthOfPlane(pb, 0), sh = CVPixelBufferGetHeightOfPlane(pb, 0)
    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let p = base.assumingMemoryBound(to: UInt8.self)
    var d = Data(count: 9 + FrameDump.w * FrameDump.h)
    d.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
      var dt = t - t0
      memcpy(o.baseAddress!, &dt, 8)
      o[8] = delivered ? 1 : 0
      for y in 0..<FrameDump.h {
        let row = p + (y * sh / FrameDump.h) * bpr
        for x in 0..<FrameDump.w { o[9 + y * FrameDump.w + x] = row[x * sw / FrameDump.w] }
      }
    }
    count += 1
    q.async { [fh] in fh.write(d) }
    return true
  }

  private var closed = false
  func close() {
    guard !closed else { return }
    closed = true
    q.async { [fh] in try? fh.close() }
  }
}

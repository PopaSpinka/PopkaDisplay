// Фильм из PopkaTV на экраны (docs/VIDEO.md, «PopkaTV»). Плеер на телефоне сам разжимает фильм и сжимает его в поток
// H.264 для Mac; приложение PopkaTV на Mac отдаёт сюда каждый кадр этого потока, как пришёл (до своего разжатия), с
// мигом, когда он виден на Mac. Здесь кадры складываются в живой поток Matroska — заголовок дорожки (из SPS/PPS
// опорного кадра) и по кластеру на кадр — и идут в то же хранилище, что куски YouTube (MseStore): экраны забирают его
// по HTTP с раздачи (MseServer) и играют, как видео по адресу. Ничего не пережимается.
import Foundation

@MainActor
final class LiveMux {
  let store: MseStore
  private var config: Data?        // avcC нынешней дорожки
  private var size = (0, 0)
  private(set) var frames = 0
  private(set) var keys = 0

  init(store: MseStore) { self.store = store }

  /// Кадр потока: Annex B (как отдал WebRTC), время — мс (линия экрана — в них же), опорный ли, размер (0 — из SPS).
  /// До первого опорного кадра — ничего: экрану не с чего начать.
  func frame(_ annexB: Data, ms: Double, key: Bool, width: Int, height: Int) {
    let nals = LiveMux.nals(annexB)
    if key, let sps = nals.first(where: { $0.first.map { $0 & 0x1F } == 7 }),
       let pps = nals.first(where: { $0.first.map { $0 & 0x1F } == 8 }) {
      let avcC = LiveMux.avcC(sps: sps, pps: pps)
      let dims = width > 0 && height > 0 ? (width, height) : (LiveMux.spsSize(sps) ?? (0, 0))
      if avcC != config || dims != size {   // новая дорожка (другой размер, уровень) — новый заголовок
        config = avcC; size = dims
        store.append(LiveMux.header(avcC: avcC, width: dims.0, height: dims.1), start: nil, end: nil)
      }
    }
    guard config != nil else { return }
    var block = Data()
    for n in nals where n.first.map({ $0 & 0x1F }) != 9 {   // разделитель кадров (AUD) Matroska не нужен
      var len = UInt32(n.count).bigEndian
      block.append(Data(bytes: &len, count: 4))
      block.append(n)
    }
    guard !block.isEmpty else { return }
    let tc = UInt64(max(0, ms.rounded()))
    var body = LiveMux.element(0xE7, LiveMux.uint(tc))   // Timecode кластера — мс (TimecodeScale 1 мс)
    var simple = Data([0x81, 0x00, 0x00, key ? 0x80 : 0x00])   // дорожка 1, смещение 0, опорный — флаг
    simple.append(block)
    body.append(LiveMux.element(0xA3, simple))
    store.append(LiveMux.element(0x1F43B675, body), start: Double(tc) / 1000, end: nil, unit: key)
    frames += 1
    if key { keys += 1 }
  }

  // MARK: Matroska

  /// EBML и Segment неизвестной длины (живой поток), Info, Tracks: одна дорожка H.264 (avcC — CodecPrivate).
  static func header(avcC: Data, width: Int, height: Int) -> Data {
    var ebml = Data()
    ebml.append(element(0x4286, uint(1)))          // EBMLVersion
    ebml.append(element(0x42F7, uint(1)))          // EBMLReadVersion
    ebml.append(element(0x42F2, uint(4)))          // EBMLMaxIDLength
    ebml.append(element(0x42F3, uint(8)))          // EBMLMaxSizeLength
    ebml.append(element(0x4282, Data("matroska".utf8)))
    ebml.append(element(0x4287, uint(4)))          // DocTypeVersion
    ebml.append(element(0x4285, uint(2)))          // DocTypeReadVersion
    var info = Data()
    info.append(element(0x2AD7B1, uint(1_000_000)))   // TimecodeScale: 1 мс
    info.append(element(0x4D80, Data("PopkaDisplay".utf8)))
    info.append(element(0x5741, Data("PopkaDisplay".utf8)))
    var video = Data()
    video.append(element(0xB0, uint(UInt64(width))))
    video.append(element(0xBA, uint(UInt64(height))))
    var track = Data()
    track.append(element(0xD7, uint(1)))           // TrackNumber
    track.append(element(0x73C5, uint(1)))         // TrackUID
    track.append(element(0x83, uint(1)))           // TrackType: видео
    track.append(element(0x9C, uint(0)))           // FlagLacing
    track.append(element(0x86, Data("V_MPEG4/ISO/AVC".utf8)))
    track.append(element(0x63A2, avcC))
    // DefaultDuration (нс): у каждого кадра своё время, а это — подсказка распаковщикам, сколько кадров в секунду
    // (ffmpeg без неё читает 40 кадров, чтобы узнать, — 1,7 с до первого кадра)
    track.append(element(0x23E383, uint(41_666_667)))
    track.append(element(0xE0, video))
    var out = element(0x1A45DFA3, ebml)
    out.append(contentsOf: [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    out.append(element(0x1549A966, info))
    out.append(element(0x1654AE6B, element(0xAE, track)))
    return out
  }

  /// Элемент EBML: ID (как пишется, с битами длины), длина — 8 байт (так проще; разбор не различает).
  static func element(_ id: UInt32, _ body: Data) -> Data {
    var out = Data()
    var bytes = withUnsafeBytes(of: id.bigEndian, Array.init)
    while bytes.count > 1 && bytes[0] == 0 { bytes.removeFirst() }
    out.append(contentsOf: bytes)
    let n = UInt64(body.count)
    out.append(0x01)
    for k in (0..<7).reversed() { out.append(UInt8(truncatingIfNeeded: n >> (8 * UInt64(k)))) }
    out.append(body)
    return out
  }

  static func uint(_ v: UInt64) -> Data {
    var bytes = withUnsafeBytes(of: v.bigEndian, Array.init)
    while bytes.count > 1 && bytes[0] == 0 { bytes.removeFirst() }
    return Data(bytes)
  }

  // MARK: H.264

  /// Блоки NAL из Annex B (разделители 00 00 01 и 00 00 00 01).
  static func nals(_ d: Data) -> [Data] {
    let b = [UInt8](d)
    var starts: [(at: Int, len: Int)] = []
    var i = 0
    while i + 2 < b.count {
      if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
        let four = i > 0 && b[i - 1] == 0
        starts.append(four ? (i - 1, 4) : (i, 3))
        i += 3
      } else { i += 1 }
    }
    var out: [Data] = []
    for (k, s) in starts.enumerated() {
      let from = s.at + s.len, to = k + 1 < starts.count ? starts[k + 1].at : b.count
      if to > from { out.append(Data(b[from..<to])) }
    }
    return out
  }

  /// AVCDecoderConfigurationRecord: профиль и уровень — из SPS, длина NAL — 4 байта, по одному SPS и PPS.
  static func avcC(sps: Data, pps: Data) -> Data {
    let s = [UInt8](sps)
    var out = Data([1, s.count > 1 ? s[1] : 66, s.count > 2 ? s[2] : 0, s.count > 3 ? s[3] : 31, 0xFF, 0xE1])
    out.append(contentsOf: [UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)])
    out.append(sps)
    out.append(1)
    out.append(contentsOf: [UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)])
    out.append(pps)
    return out
  }

  /// Ширина и высота кадра из SPS (с обрезкой). nil — не разобрать.
  static func spsSize(_ sps: Data) -> (Int, Int)? {
    // без байтов-защит 00 00 03
    var raw: [UInt8] = []
    var zeros = 0
    for byte in sps.dropFirst() {
      if zeros >= 2 && byte == 3 { zeros = 0; continue }
      zeros = byte == 0 ? zeros + 1 : 0
      raw.append(byte)
    }
    var bit = 0
    func u(_ n: Int) -> Int? {
      var v = 0
      for _ in 0..<n {
        guard bit / 8 < raw.count else { return nil }
        v = v << 1 | Int(raw[bit / 8] >> (7 - UInt8(bit % 8)) & 1)
        bit += 1
      }
      return v
    }
    func ue() -> Int? {
      var lead = 0
      while true {
        guard let b = u(1) else { return nil }
        if b == 1 { break }
        lead += 1
        if lead > 31 { return nil }
      }
      guard let rest = u(lead) else { return nil }
      return (1 << lead) - 1 + rest
    }
    guard let profile = u(8), u(16) != nil, ue() != nil else { return nil }   // профиль, ограничения и уровень, номер SPS
    var chroma = 1
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
      guard let c = ue() else { return nil }
      chroma = c
      if c == 3 { _ = u(1) }
      guard ue() != nil, ue() != nil, u(1) != nil, let scaling = u(1) else { return nil }
      if scaling == 1 {
        for k in 0..<(c == 3 ? 12 : 8) {
          guard let present = u(1) else { return nil }
          if present == 1 {
            var last = 8, next = 8
            for _ in 0..<(k < 6 ? 16 : 64) where next != 0 {
              guard let d = ue() else { return nil }
              let delta = (d & 1) == 1 ? (d + 1) / 2 : -(d / 2)
              next = (last + delta + 256) % 256
              last = next == 0 ? last : next
            }
          }
        }
      }
    }
    guard ue() != nil, let poc = ue() else { return nil }   // log2_max_frame_num, pic_order_cnt_type
    if poc == 0 { guard ue() != nil else { return nil } }
    else if poc == 1 {
      guard u(1) != nil, ue() != nil, ue() != nil, let n = ue() else { return nil }
      for _ in 0..<n { guard ue() != nil else { return nil } }
    }
    guard ue() != nil, u(1) != nil, let wm = ue(), let hm = ue(), let frameOnly = u(1) else { return nil }
    if frameOnly == 0 { _ = u(1) }
    guard u(1) != nil, let crop = u(1) else { return nil }
    var w = (wm + 1) * 16, h = (hm + 1) * 16 * (2 - frameOnly)
    if crop == 1, let l = ue(), let r = ue(), let t = ue(), let b = ue() {
      let cx = chroma == 0 || chroma == 3 ? 1 : 2, cy = (chroma == 1 ? 2 : 1) * (2 - frameOnly)
      w -= (l + r) * cx
      h -= (t + b) * cy
    }
    return w > 0 && h > 0 ? (w, h) : nil
  }
}

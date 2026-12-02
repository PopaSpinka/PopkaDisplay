// Видео кусками на экраны (docs/VIDEO.md, «YouTube» и «PopkaTV»). У YouTube нет ссылки на файл: страница собирает
// видео из кусков сама (MSE) — расширение Chrome копирует каждый кусок видеодорожки, который страница кладёт в <video>,
// и шлёт сюда; у PopkaTV — живой поток из кадров телефона (LiveMux). Здесь куски хранятся по порядку (с временем,
// которое они покрыли), а экраны забирают их как обычный файл по HTTP с этого Mac: GET /mse/<ключ>/<номер>?from=<сек> —
// начальный кусок (заголовок дорожки) и дальше куски с того, где начинается нужное время, и новые по мере прихода. Так
// Малинке и планшету не нужно ничего нового: они уже умеют играть видео по адресу. Пускаются только экраны (их адреса)
// и только с ключом этого запуска.
import Foundation
import Network

@MainActor
final class MseStore {
  struct Entry {
    let gen: Int          // какой заголовок дорожки (смена качества — новый)
    let data: Data
    let unit: Bool        // начинается с начала блока (кластер WebM, moof MP4) — отсюда можно начать
    var start: Double?, end: Double?   // какое время покрыл (сек; от страницы)
  }
  var mime: String
  let label: String                    // для журнала: «YouTube», «PopkaTV»
  var limit = 400 << 20                // больше — старое прочь
  private(set) var inits: [Int: Data] = [:]
  private(set) var entries: [Entry] = []
  private(set) var base = 0            // номер первого хранимого куска (старые выброшены)
  private(set) var bytes = 0
  private var gen = -1
  var onAppend: (() -> Void)?

  init(mime: String, label: String = "YouTube") { self.mime = mime; self.label = label }

  private var tcScale: [Int: Double] = [:]   // WebM: единица времени кластеров (с), из заголовка
  private var untimed: Int?                   // кусок-начало блока без времени — получит время следующего

  /// Кусок от страницы — по порядку. Заголовок дорожки (EBML WebM, ftyp MP4) — новое поколение. Время начала куска —
  /// из метки кластера WebM (точнее), иначе — от страницы; начало блока без времени получает время следующего куска.
  /// WebM «заголовок + кластеры» в одном куске (YouTube с 27.11.2026 кладёт так каждый кусок: было 35 «дорожек» за
  /// секунду, и экран не находил нужного места — «Server returned 5XX») — разрезать: заголовок с той же дорожкой
  /// (Tracks и единица времени — те же) — не новое поколение, кластеры — обычными кусками. unit — начало блока ли
  /// (опорный кадр), если знает тот, кто кладёт (PopkaTV: кластер на каждый кадр); иначе — каждый кластер.
  func append(_ data: Data, start: Double?, end: Double?, unit isUnit: Bool? = nil) {
    var d = data
    if MseStore.isInit(d) {
      let split = MseStore.splitAtCluster(d)
      let head = split?.head ?? d
      let live = MseStore.liveInit(head), scale = MseStore.webmTimecodeScale(head)
      let same = gen >= 0 && inits[gen].map { MseStore.tracks($0) } == MseStore.tracks(live) && MseStore.tracks(live) != nil
        && tcScale[gen] == scale
      if !same {
        gen += 1
        inits[gen] = live
        MseStore.log?("видео \(label): заголовок дорожки \(gen): \(MseStore.outline(d)) → \(MseStore.outline(live))" +
                      (split != nil ? " (заголовок — в каждом куске)" : ""))
        tcScale[gen] = scale
        untimed = nil
      }
      guard let rest = split?.rest else { onAppend?(); return }
      d = rest
    }
    guard gen >= 0 else { return }   // кусок без заголовка — некуда
    let unit = isUnit ?? MseStore.isUnit(d)
    var t = start
    if unit, let sc = tcScale[gen], let tc = MseStore.clusterTimecode(d) { t = Double(tc) * sc }
    if let t, let u = untimed, u - base >= 0, u - base < entries.count, entries[u - base].start == nil { entries[u - base].start = t }
    untimed = unit && t == nil ? base + entries.count : (t != nil ? nil : untimed)
    entries.append(Entry(gen: gen, data: d, unit: unit, start: t, end: end))
    bytes += d.count
    while bytes > limit, entries.count > 1 {   // больше предела — старое прочь
      bytes -= entries.removeFirst().data.count
      base += 1
    }
    onAppend?()
  }

  /// Откуда отдавать, чтобы начать со времени t: с ближайшего начала блока (опорного кадра). Позже t — экран
  /// покажет его, когда придёт его время; раньше — распакует от него до t (примерно вдвое быстрее, чем идёт видео).
  /// Что быстрее — то и берём: ждать следующего или догонять от прежнего.
  func startIndex(for t: Double) -> Int? {
    var prev: Int?, next: Int?
    for (i, e) in entries.enumerated() where e.unit {
      guard let s = e.start else { continue }
      if s <= t + 0.05 { if prev == nil || (entries[prev!].start ?? 0) <= s { prev = i } }
      else if next == nil || s < (entries[next!].start ?? .infinity) { next = i }
    }
    var best = prev
    if let n = next, let ns = entries[n].start, ns - t < 1.5,
       prev == nil || ns - t < t - (entries[prev!].start ?? t) { best = n }
    if best == nil { best = entries.firstIndex { $0.unit } }
    return best.map { $0 + base }
  }

  func entry(_ abs: Int) -> Entry? {
    let i = abs - base
    return i >= 0 && i < entries.count ? entries[i] : nil
  }
  var endIndex: Int { base + entries.count }

  // EBML: число переменной длины (vint) с позиции i; keep — с битом длины (так пишутся ID)
  private static func vint(_ b: [UInt8], _ i: Int, keep: Bool = false) -> (v: UInt64, len: Int)? {
    guard i < b.count else { return nil }
    let first = b[i]
    var len = 1, mask: UInt8 = 0x80
    while len <= 8 && first & mask == 0 { len += 1; mask >>= 1 }
    guard len <= 8, i + len <= b.count else { return nil }
    var v = UInt64(keep ? first : first & (mask &- 1))
    for k in 1..<len { v = v << 8 | UInt64(b[i + k]) }
    return (v, len)
  }

  /// WebM: заголовок дорожки YouTube — из полного файла: в нём SeekHead и Cues указывают на места в том файле (до 6 ГБ),
  /// и распаковщик экрана прыгал туда по HTTP (Android: «new range: offset=6004691787» → ошибка → видео заново по
  /// кругу; Малинка висела). Для раздачи — живой поток: длина Segment — «неизвестна», SeekHead, Cues и Void — прочь.
  nonisolated(unsafe) static var log: ((String) -> Void)?
  /// Из чего состоит заголовок WebM: ID верхних элементов и их длины (для журнала).
  static func outline(_ d: Data) -> String {
    let b = [UInt8](d)
    var parts: [String] = ["\(b.count) Б"]
    guard let hs = vint(b, 4) else { return parts[0] }
    var i = 4 + hs.len + Int(hs.v)
    guard i + 4 <= b.count, let ss = vint(b, i + 4) else { return parts[0] }
    parts.append("Segment(\(ss.v == (UInt64(1) << UInt64(7 * ss.len)) - 1 ? "?" : String(ss.v)))")
    i += 4 + ss.len
    while i < b.count, parts.count < 16 {
      guard let id = vint(b, i, keep: true), let sz = vint(b, i + id.len) else { break }
      parts.append(String(format: "%X:%llu", id.v, sz.v))
      i += id.len + sz.len + Int(min(sz.v, UInt64(b.count)))
    }
    return parts.joined(separator: " ")
  }

  /// WebM: кусок «заголовок + кластеры» — заголовок (до первого кластера в Segment) и кластеры. nil — не так.
  static func splitAtCluster(_ d: Data) -> (head: Data, rest: Data)? {
    let b = [UInt8](d)
    guard b.count > 8, b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3, let hs = vint(b, 4) else { return nil }
    var i = 4 + hs.len + Int(hs.v)
    guard i + 4 <= b.count, b[i] == 0x18, b[i + 1] == 0x53, b[i + 2] == 0x80, b[i + 3] == 0x67, let ss = vint(b, i + 4) else { return nil }
    i += 4 + ss.len
    while i < b.count {
      guard let id = vint(b, i, keep: true), let sz = vint(b, i + id.len) else { return nil }
      if id.v == 0x1F43B675 { return i > 0 ? (Data(b[0..<i]), Data(b[i...])) : nil }   // Cluster
      if sz.v == (UInt64(1) << UInt64(7 * sz.len)) - 1 { return nil }   // неизвестной длины — не перешагнуть
      i += id.len + sz.len + Int(sz.v)
    }
    return nil
  }

  /// WebM: элемент Tracks (ID 0x1654AE6B) заголовка целиком — по нему видно, та же ли дорожка. nil — нет.
  static func tracks(_ d: Data) -> Data? {
    let b = [UInt8](d)
    guard b.count > 8, b[0] == 0x1A, b[1] == 0x45, let hs = vint(b, 4) else { return nil }
    var i = 4 + hs.len + Int(hs.v)
    guard i + 4 <= b.count, let ss = vint(b, i + 4) else { return nil }
    i += 4 + ss.len
    while i < b.count {
      guard let id = vint(b, i, keep: true), let sz = vint(b, i + id.len) else { return nil }
      let end = i + id.len + sz.len + Int(min(sz.v, UInt64(b.count)))
      if id.v == 0x1654AE6B { return end <= b.count ? Data(b[i..<end]) : nil }
      if sz.v == (UInt64(1) << UInt64(7 * sz.len)) - 1 { return nil }
      i = end
    }
    return nil
  }

  static func liveInit(_ d: Data) -> Data {
    let b = [UInt8](d)
    guard b.count > 8, b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3,
          let hs = vint(b, 4), 4 + hs.len + Int(hs.v) < b.count else { return d }
    var i = 4 + hs.len + Int(hs.v)   // конец заголовка EBML
    guard i + 4 <= b.count, b[i] == 0x18, b[i + 1] == 0x53, b[i + 2] == 0x80, b[i + 3] == 0x67, let ss = vint(b, i + 4) else { return d }
    var out = [UInt8](b[0..<i])
    out += [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]   // Segment неизвестной длины
    i += 4 + ss.len
    while i < b.count {
      guard let id = vint(b, i, keep: true), let sz = vint(b, i + id.len) else { break }
      let unknown = sz.v == (UInt64(1) << UInt64(7 * sz.len)) - 1
      let end = unknown ? b.count : min(b.count, i + id.len + sz.len + Int(sz.v))
      if ![0x114D9B74, 0x1C53BB6B, 0xEC].contains(id.v) { out += b[i..<end] }   // SeekHead, Cues, Void
      i = end
    }
    return Data(out)
  }

  /// WebM: TimecodeScale из Info (нс на единицу; нет — 1 мс) → секунды на единицу. nil — не WebM.
  static func webmTimecodeScale(_ d: Data) -> Double? {
    let b = [UInt8](d.prefix(4096))
    guard b.count > 4, b[0] == 0x1A, b[1] == 0x45 else { return nil }
    var i = 0
    while i + 3 < b.count {   // ID 0x2AD7B1 — TimecodeScale
      if b[i] == 0x2A && b[i + 1] == 0xD7 && b[i + 2] == 0xB1, let sz = vint(b, i + 3), i + 3 + sz.len + Int(sz.v) <= b.count, sz.v <= 8 {
        var v: UInt64 = 0
        for k in 0..<Int(sz.v) { v = v << 8 | UInt64(b[i + 3 + sz.len + k]) }
        return Double(v) / 1e9
      }
      i += 1
    }
    return 1e-3
  }

  /// WebM: метка времени кластера (первый ребёнок — Timecode, ID 0xE7). nil — не кластер или не нашлась.
  static func clusterTimecode(_ d: Data) -> UInt64? {
    let b = [UInt8](d.prefix(64))
    guard b.count > 8, b[0] == 0x1F, b[1] == 0x43, b[2] == 0xB6, b[3] == 0x75, let sz = vint(b, 4) else { return nil }
    let j = 4 + sz.len
    guard j + 1 < b.count, b[j] == 0xE7, let tl = vint(b, j + 1), tl.v <= 8, j + 1 + tl.len + Int(tl.v) <= b.count else { return nil }
    var v: UInt64 = 0
    for k in 0..<Int(tl.v) { v = v << 8 | UInt64(b[j + 1 + tl.len + k]) }
    return v
  }

  static func isInit(_ d: Data) -> Bool {
    guard d.count >= 8 else { return false }
    if d[d.startIndex] == 0x1A && d[d.startIndex + 1] == 0x45 && d[d.startIndex + 2] == 0xDF && d[d.startIndex + 3] == 0xA3 { return true }
    return d.subdata(in: d.startIndex + 4 ..< d.startIndex + 8) == Data("ftyp".utf8)
  }
  static func isUnit(_ d: Data) -> Bool {
    guard d.count >= 8 else { return false }
    if d[d.startIndex] == 0x1F && d[d.startIndex + 1] == 0x43 && d[d.startIndex + 2] == 0xB6 && d[d.startIndex + 3] == 0x75 { return true }
    let box = d.subdata(in: d.startIndex + 4 ..< d.startIndex + 8)
    return box == Data("moof".utf8) || box == Data("styp".utf8) || box == Data("sidx".utf8)
  }
}

@MainActor
final class MseServer {
  static let port: UInt16 = 47801
  let key = (0..<16).map { _ in String("abcdefghijkmnpqrstuvwxyz23456789".randomElement()!) }.joined()
  var store: (UInt32) -> MseStore? = { _ in nil }
  var allowed: () -> Set<String> = { [] }   // адреса экранов
  var onLog: ((String) -> Void)?
  private var listener: NWListener?
  private var streams: [ObjectIdentifier: Stream] = [:]
  // запросы, для которых кусков вокруг нужного времени ещё нет (страница только начала их класть) — ждут до 8 с
  private var waiting: [(conn: NWConnection, sid: UInt32, from: Double, until: Date)] = []
  private var timer: Timer?

  private final class Stream {
    let conn: NWConnection
    let sid: UInt32
    var next: Int       // какой кусок отдать следующим
    var gen: Int
    var sending = false, done = false
    var sent = 0
    init(conn: NWConnection, sid: UInt32, next: Int, gen: Int) { self.conn = conn; self.sid = sid; self.next = next; self.gen = gen }
  }

  func start() {
    let p = NWParameters.tcp
    p.allowLocalEndpointReuse = true
    do {
      let l = try NWListener(using: p, on: NWEndpoint.Port(rawValue: MseServer.port)!)
      l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
      l.stateUpdateHandler = { [weak self] st in
        MainActor.assumeIsolated { if case .failed(let e) = st { self?.onLog?("видео: раздача не слушает — \(e)") } }
      }
      l.start(queue: .main)
      listener = l
    } catch {
      onLog?("видео: раздачу не запустить — \(error)")
    }
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.retry() } }
  }

  private func retry() {
    let w = waiting
    waiting = []
    for r in w { begin(r.conn, sid: r.sid, from: r.from, until: r.until) }
  }

  /// Адрес для экрана: свой адрес Mac (каким его видит экран), ключ, номер видео, с какого времени; live — живой
  /// поток (PopkaTV): кадр приходит перед самым показом, экран разжимает его без задержки (Малинка — без потоков по
  /// кадрам).
  func url(host: String, sid: UInt32, from: Double, live: Bool = false) -> String? {
    guard let me = NetPath.localAddress(to: host) else { return nil }
    return String(format: "http://%@:%d/mse/%@/%u?from=%.3f%@", me, Int(MseServer.port), key, sid, max(0, from), live ? "&live=1" : "")
  }

  /// Новые куски — всем, кто ждёт.
  func pump() {
    for s in streams.values where !s.sending { send(s) }
    if !waiting.isEmpty { retry() }
  }

  private func accept(_ c: NWConnection) {
    if case .hostPort(let h, _) = c.endpoint {
      let ip = "\(h)".split(separator: "%").first.map(String.init) ?? ""
      if !allowed().contains(ip.replacingOccurrences(of: "::ffff:", with: "")) { c.cancel(); return }
    }
    c.start(queue: .main)
    c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
      MainActor.assumeIsolated {
        guard let self, let data, let req = String(data: data, encoding: .utf8) else { c.cancel(); return }
        self.request(req, c)
      }
    }
  }

  private func request(_ req: String, _ c: NWConnection) {
    // GET /mse/<ключ>/<номер>?from=<сек> HTTP/1.1
    let line = req.split(separator: "\r\n").first.map(String.init) ?? ""
    let parts = line.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET", let u = URLComponents(string: String(parts[1])) else { return reply(c, 400) }
    let path = u.path.split(separator: "/")
    guard path.count == 3, path[0] == "mse", path[1] == key, let sid = UInt32(path[2]), let st = store(sid) else { return reply(c, 404) }
    _ = st   // перемотку по байтам не умеем: экран открывает заново с нужного времени
    let from = Double(u.queryItems?.first { $0.name == "from" }?.value ?? "0") ?? 0
    begin(c, sid: sid, from: from, until: Date().addingTimeInterval(8))
  }

  /// Начать раздачу с нужного времени. Кусков вокруг него ещё нет (страница только начала их класть, было: 5XX и
  /// «значок гаснет»; или старт далеко позади — экран не догонял, 0 кадров) — подождать, до 8 с; потом — как есть.
  private func begin(_ c: NWConnection, sid: UInt32, from: Double, until: Date) {
    guard let st = store(sid) else { return reply(c, 404) }
    let pick = st.startIndex(for: from)
    let near = pick.flatMap { st.entry($0)?.start }.map { $0 >= from - 12 && $0 <= from + 1.6 } ?? false
    if !near && Date() < until { waiting.append((c, sid, from, until)); return }
    guard let i = pick, let e = st.entry(i), let ini = st.inits[e.gen] else { return reply(c, 503) }
    let head = "HTTP/1.1 200 OK\r\nContent-Type: \(st.mime.split(separator: ";").first ?? "video/webm")\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
    let s = Stream(conn: c, sid: sid, next: i, gen: e.gen)
    let k = ObjectIdentifier(s)
    streams[k] = s
    c.stateUpdateHandler = { [weak self] st in
      MainActor.assumeIsolated {
        switch st {
        case .failed, .cancelled: self?.streams[k] = nil
        default: break
        }
      }
    }
    onLog?(String(format: "видео %@: экран забирает %u с %.1f с — с куска %d (блок с %.1f с, всего %d, поколение %d)%@", st.label, sid, from, i,
                  e.start ?? -1, st.endIndex, e.gen, near ? "" : " — нужного места нет, как есть"))
    // какие куски пойдут следом: время начала (· — без времени), блок ли (*), размер — порядок важен для экрана
    onLog?("видео \(st.label): дальше — " + (i..<min(i + 14, st.endIndex)).compactMap { st.entry($0) }.map {
      ($0.start.map { String(format: "%.1f", $0) } ?? "·") + ($0.unit ? "*" : "") + "/\($0.data.count / 1024)К" + ($0.gen != e.gen ? "/g\($0.gen)" : "")
    }.joined(separator: " "))
    var first = Data(head.utf8)
    first.append(ini)
    s.sending = true
    c.send(content: first, completion: .contentProcessed { [weak self] err in
      MainActor.assumeIsolated {
        s.sending = false
        if err != nil { s.done = true; self?.streams[k] = nil; return }
        self?.send(s)
      }
    })
  }

  /// Следующий кусок того же поколения; новых нет — подождать (pump); сменилось качество — конец (экран откроют заново).
  private func send(_ s: Stream) {
    guard !s.done, !s.sending, let st = store(s.sid) else { return }
    guard let e = st.entry(s.next) else {
      if s.next < (st.endIndex - st.entries.count) { finish(s) }   // нужное уже выброшено
      return
    }
    if e.gen != s.gen { finish(s); return }
    s.next += 1
    s.sending = true
    s.sent += e.data.count
    s.conn.send(content: e.data, completion: .contentProcessed { [weak self] err in
      MainActor.assumeIsolated {
        s.sending = false
        if err != nil { s.done = true; self?.streams[ObjectIdentifier(s)] = nil; return }
        self?.send(s)
      }
    })
  }

  private func finish(_ s: Stream) {
    s.done = true
    s.conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in s.conn.cancel() })
    streams[ObjectIdentifier(s)] = nil
  }

  private func reply(_ c: NWConnection, _ code: Int) {
    let r = "HTTP/1.1 \(code) \(code == 404 ? "Not Found" : code == 503 ? "Not Ready" : "Bad Request")\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    c.send(content: Data(r.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
  }

  /// Видео кончилось (страница ушла) — его раздачи закрыть.
  func close(_ sid: UInt32) { for s in streams.values where s.sid == sid { finish(s) } }
}

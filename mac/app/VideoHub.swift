// Видео на экраны (docs/VIDEO.md). Плееры этого Mac — приложение PopkaTV (фильм с плеера на телефоне) и расширение
// Chrome (YouTube) — говорят с программой по WebSocket на 127.0.0.1:47800 (JSON; язык прежнего «Экрана Pixel» плюс
// выбор экрана): сверяют часы (ping/pong), кладут видео кусками (PopkaTV — кадрами, live и frame; YouTube — mse и
// append), просят показать его на экране (cast — линия времени, screen), шлют новые линии (tl) и «хватит» (stop). Каждый
// экран — своё видео: монитор Малинки, планшет, оба сразу (выбор пользователя — по значку на экран). Хаб передаёт
// экрану адрес раздачи (MseServer) и линию в часах экрана, а плееру — что с видео на каждом экране (ready, shown,
// buffering, error, stopped). Звук остаётся на Mac. Сайты не пускаются: проверка Origin. Панель (круг ▶ у экрана)
// знает от PopkaTV, открыт ли в нём фильм и что играет (film: название, сезон, серия, место), зовёт его на экран (want —
// плеер сам начинает показ), забирает с экрана обратно в плеер (stopped без надписи) и управляет им строкой плеера
// (control: ⏯, ⏮ ⏭ — серии, место на полосе).
import Foundation
import Network

/// Что играет в плеере PopkaTV — строка плеера в панели (docs/APP.md, «Плеер в панели»). Время — в секундах.
struct NowPlaying: Equatable {
  var title: String
  var series: Bool
  var season: Int, episode: Int
  var position: Double, duration: Double
  var playing: Bool
  var canPrevious: Bool, canNext: Bool
}

@MainActor
final class VideoHub {
  /// Экран для видео. engine — сеанс с ним (nil — ещё нет: prepare его откроет); name — для таблички плеера
  /// («Воспроизводится на мониторе»); release — видео на нём давно нет (сеанс только ради видео — закрыть).
  struct Screen {
    let id: String
    let name: String
    let engine: Engine?
    var prepare: (() -> Void)? = nil
    var release: (() -> Void)? = nil
  }
  var screens: () -> [Screen] = { [] }
  var onLog: ((String) -> Void)?
  /// Экраны, где сейчас видео (открыто или открывается), — при перемене: программе (клавиши Малинки, крышка).
  var onBusy: ((Set<String>) -> Void)?
  private(set) var busy: Set<String> = []
  /// Что видно панели поменялось: видео на экранах, фильм в плеере, «зову на экран».
  var onChange: (() -> Void)?
  /// В плеере открыт фильм (PopkaTV сказал film) — круг ▶ у экранов есть, и фильм можно позвать на экран.
  var hasFilm: Bool { clients.values.contains { $0.hello && $0.film } }
  /// Экраны, куда фильм позван из панели и ещё не пришёл (не дольше 15 с).
  var wanted: Set<String> { Set(wants.keys) }
  /// Что играет — у плеера, последним сказавшего «фильм открыт».
  var nowPlaying: NowPlaying? { filmClient.flatMap { clients[$0]?.now } }
  private var filmClient: ObjectIdentifier? {
    clients.filter { $0.value.hello && $0.value.film }.max { $0.value.filmAt < $1.value.filmAt }?.key
  }
  static let port: UInt16 = 47800

  private final class Client {
    let conn: NWConnection
    var hello = false
    var film = false             // PopkaTV: фильм открыт (картинка в плеере) — его можно позвать на экран
    var filmAt: UInt64 = 0       // когда сказал — позвать к последнему
    var now: NowPlaying?         // что играет (пока фильм открыт)
    init(_ c: NWConnection) { conn = c }
  }
  private struct Session {
    let sid: String, num: UInt32, client: ObjectIdentifier, screen: String
    var title = ""
    var media: Int64, rate: Int32, macAt: UInt64
    var live = false           // PopkaTV: живой поток кадров (иначе — куски YouTube)
    var dev: UInt32 = 0        // номер видео на экране (новый при каждом открытии с нового места)
    var opens = 0
    var opened = false
    var said: (state: UInt8, media: Int64)?   // что последним передано плееру (экран повторяет раз в секунду)
    var started: UInt64        // открыто на экране (у YouTube — и заново): отсюда — «первый кадр через», 20 с без ответа
    var lastOpen: UInt64 = 0, lastTime: UInt64 = 0
    var key: String { VideoHub.key(sid, screen) }
  }
  private var listener: NWListener?
  private var clients: [ObjectIdentifier: Client] = [:]
  private var sessions: [String: Session] = [:] {
    didSet {
      let b = Set(sessions.values.map(\.screen))
      if b != busy { busy = b; onBusy?(b); onChange?() }
    }
  }
  private var timer: Timer?
  private var lastState = ""
  private var lastUse: [String: UInt64] = [:]   // экран → когда на нём последний раз было видео
  private var wants: [String: (at: UInt64, sent: Bool)] = [:] { didSet { if Set(wants.keys) != Set(oldValue.keys) { onChange?() } } }
  // куски видео — по номеру видео плеера (PopkaTV — с упаковщиком кадров); раздача экранам по HTTP
  private var stores: [UInt32: (store: MseStore, client: ObjectIdentifier, mux: LiveMux?)] = [:]
  let mse = MseServer()

  func start() {
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    ws.maximumMessageSize = 64 << 20   // куски YouTube — до нескольких МБ, опорный кадр PopkaTV — до сотен КБ
    ws.setClientRequestHandler(.main) { _, headers in
      let origin = headers.first { $0.name.lowercased() == "origin" }?.value
      return NWProtocolWebSocket.Response(status: VideoHub.allowed(origin) ? .accept : .reject, subprotocol: nil)
    }
    let p = NWParameters.tcp
    p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    p.requiredInterfaceType = .loopback   // только этот Mac
    p.allowLocalEndpointReuse = true
    do {
      let l = try NWListener(using: p, on: NWEndpoint.Port(rawValue: VideoHub.port)!)
      l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
      l.stateUpdateHandler = { [weak self] st in
        MainActor.assumeIsolated {
          if case .failed(let e) = st { self?.onLog?("видео: хаб не слушает — \(e)") }
          if case .ready = st { self?.onLog?("видео: хаб слушает 127.0.0.1:\(VideoHub.port)") }
        }
      }
      l.start(queue: .main)
      listener = l
    } catch {
      onLog?("видео: хаб не запустить — \(error)")
    }
    mse.store = { [weak self] n in self?.stores[n]?.store }
    mse.allowed = { [weak self] in Set((self?.screens() ?? []).compactMap { $0.engine?.options.host }) }
    mse.onLog = { [weak self] in self?.onLog?($0) }
    MseStore.log = { [weak self] m in DispatchQueue.main.async { self?.onLog?(m) } }
    mse.start()
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    RunLoop.main.add(timer!, forMode: .common)   // и пока открыто меню
  }

  /// Программы этого Mac (без Origin — не браузер: приложение PopkaTV) и расширения Chrome; страницы сайтов — нет.
  nonisolated static func allowed(_ origin: String?) -> Bool {
    guard let origin, let u = URL(string: origin), let scheme = u.scheme else { return true }
    return scheme == "chrome-extension"
  }

  // MARK: связь с плеерами

  private func accept(_ c: NWConnection) {
    let cl = Client(c)
    let key = ObjectIdentifier(cl)
    clients[key] = cl
    c.stateUpdateHandler = { [weak self] st in
      MainActor.assumeIsolated {
        switch st {
        case .failed, .cancelled: self?.drop(key)
        default: break
        }
      }
    }
    c.start(queue: .main)
    receive(key)
  }

  private func receive(_ key: ObjectIdentifier) {
    guard let cl = clients[key] else { return }
    cl.conn.receiveMessage { [weak self] data, ctx, _, err in
      MainActor.assumeIsolated {
        guard let self else { return }
        let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        if let data, !data.isEmpty {
          if meta?.opcode == .binary { self.binary(data, from: key) }
          else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.handle(obj, from: key) }
        }
        if err != nil { self.drop(key); return }
        if ctx?.isFinal == true { self.drop(key); return }
        self.receive(key)
      }
    }
  }

  private func drop(_ key: ObjectIdentifier) {
    guard let cl = clients.removeValue(forKey: key) else { return }
    cl.conn.cancel()
    if cl.film { onChange?() }
    for (k, s) in sessions where s.client == key {   // плеер закрыли — видео с экранов убрать
      stopOnScreen(s)
      sessions[k] = nil
      onLog?("видео \(s.sid) → \(s.screen): плеер закрылся — убираю")
    }
    for (n, v) in stores where v.client == key { stores[n] = nil; mse.close(n) }
  }

  private func send(_ obj: [String: Any], to key: ObjectIdentifier) {
    guard let cl = clients[key], let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    let meta = NWProtocolWebSocket.Metadata(opcode: .text)
    let ctx = NWConnection.ContentContext(identifier: "json", metadata: [meta])
    cl.conn.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
  }

  private func stateMessage(_ list: [Screen]) -> [String: Any] {
    ["t": "state", "phone": !list.isEmpty, "name": list.first?.name ?? "",
     "screens": list.map { ["id": $0.id, "name": $0.name] }]
  }

  // MARK: сообщения плеера

  private func handle(_ m: [String: Any], from key: ObjectIdentifier) {
    guard let t = m["t"] as? String else { return }
    switch t {
    case "hello":
      clients[key]?.hello = true
      send(stateMessage(screens()), to: key)
    case "ping":
      var r: [String: Any] = ["t": "pong", "m": Double(nowNs()) / 1e6]
      if let id = m["id"] { r["id"] = id }
      if let p = m["p"] { r["p"] = p }
      send(r, to: key)
    case "cast":
      cast(m, from: key)
    case "film":   // PopkaTV: фильм открыт или закрыт (смена серии, «Назад», плеер закрыли) и что играет
      guard let cl = clients[key] else { return }
      let on = (m["on"] as? Bool) ?? false
      let int = { (k: String) in (m[k] as? Int) ?? Int((m[k] as? Double) ?? 0) }
      let num = { (k: String) in (m[k] as? Double) ?? Double((m[k] as? Int) ?? 0) }
      let now = on ? NowPlaying(title: m["title"] as? String ?? "", series: m["series"] as? Bool ?? false,
                                season: int("season"), episode: int("episode"), position: num("position"), duration: num("duration"),
                                playing: m["playing"] as? Bool ?? false, canPrevious: m["canPrevious"] as? Bool ?? false,
                                canNext: m["canNext"] as? Bool ?? false) : nil
      let what = { (n: NowPlaying?) in n.map { "«\($0.title)»" + ($0.series ? " \($0.season)×\($0.episode)" : "") } }
      let flip = on != cl.film
      if flip || what(now) != what(cl.now) { onLog?("видео: в плеере " + (what(now).map { "фильм \($0)" } ?? "фильма нет")) }
      if flip { cl.film = on; cl.filmAt = nowNs() }
      if flip || now != cl.now { cl.now = now; onChange?() }
    case "mse":   // YouTube: новое видео — куски пойдут бинарными сообщениями (binary)
      guard let sid = m["sid"] as? String else { return }
      let n = VideoHub.num(sid)
      if let st = stores[n]?.store {   // тот же видео-номер (YouTube пересоздал плеер): тот же запас, новый заголовок
        st.mime = m["mime"] as? String ?? st.mime
      } else {
        let st = MseStore(mime: m["mime"] as? String ?? "video/webm")
        st.onAppend = { [weak self] in self?.mse.pump() }
        stores[n] = (st, key, nil)
      }
    case "live":   // PopkaTV: новый поток — кадры H.264 пойдут бинарными сообщениями (frame), здесь — в Matroska
      guard let sid = m["sid"] as? String else { return }
      let n = VideoHub.num(sid)
      if stores[n] != nil { mse.close(n) }
      let st = MseStore(mime: "video/x-matroska", label: "PopkaTV")
      st.limit = 64 << 20   // ~40 с при 12 Мбит/с: экрану нужно только «сейчас» и ближайший опорный кадр
      st.onAppend = { [weak self] in self?.mse.pump() }
      stores[n] = (st, key, LiveMux(store: st))
      onLog?("видео \(sid): поток PopkaTV — \((m["codec"] as? String) ?? "h264")")
    case "tl":   // одна линия — всем экранам этого видео
      guard let sid = m["sid"] as? String else { return }
      let media = VideoHub.us(m["media"]), rate = VideoHub.rate(m["rate"]), at = VideoHub.macNs(m["at"])
      let list = screens()
      for (k, var s) in sessions where s.sid == sid && s.client == key {
        let was = VideoHub.mediaAt(s, nowNs())
        s.media = media; s.rate = rate; s.macAt = at
        s.lastTime = nowNs()
        sessions[k] = s
        // перескочили больше чем на секунду — экран открывает видео заново с нового места
        if s.opened, abs(VideoHub.mediaAt(s, nowNs()) - was) > 1_000_000 { reopen(k, list); continue }
        if s.opened { engine(s.screen, list)?.movieTime(sid: s.dev, media: media, rate: rate, macAt: at) }
      }
    case "stop":   // screen — с этого экрана; без него — со всех (поток PopkaTV — кончен: его запас прочь)
      guard let sid = m["sid"] as? String else { return }
      let only = m["screen"] as? String
      for (k, s) in sessions where s.sid == sid && s.client == key && (only == nil || s.screen == only) {
        sessions[k] = nil
        stopOnScreen(s)
        onLog?("видео \(sid) → \(s.screen): плеер остановил")
      }
      let n = VideoHub.num(sid)
      if only == nil, let v = stores[n], v.mux != nil, v.client == key {
        onLog?("видео \(sid): поток PopkaTV кончен — кадров \(v.mux!.frames), опорных \(v.mux!.keys)")
        stores[n] = nil
        mse.close(n)
      }
    default:
      break   // media, test — пока не нужны
    }
  }

  private func cast(_ m: [String: Any], from key: ObjectIdentifier) {
    guard let sid = m["sid"] as? String else { return }
    let mode = m["mode"] as? String ?? ""
    guard mode == "mse" || mode == "live" else {   // видео по адресу (прежний веб-плеер) — больше нет
      send(["t": "error", "sid": sid, "screen": m["screen"] as? String ?? "", "msg": "видео по адресу не показываю"], to: key)
      return
    }
    if stores[VideoHub.num(sid)] == nil {
      send(["t": "error", "sid": sid, "screen": m["screen"] as? String ?? "", "msg": "кусков видео ещё нет"], to: key)
      return
    }
    let wanted = m["screen"] as? String   // без него — первый экран
    let list = screens()
    guard let screen = list.first(where: { wanted == nil || $0.id == wanted }) else {
      send(["t": "error", "sid": sid, "screen": wanted ?? "", "msg": "экран сейчас недоступен"], to: key)
      return
    }
    for (k, s) in sessions where s.screen == screen.id && s.sid != sid {   // на экране одно видео: прежнее — прочь
      sessions[k] = nil
      send(["t": "stopped", "sid": s.sid, "screen": s.screen, "msg": "на экране другое видео"], to: s.client)
    }
    var s = Session(sid: sid, num: VideoHub.num(sid), client: key, screen: screen.id,
                    media: VideoHub.us(m["media"]), rate: VideoHub.rate(m["rate"]), macAt: VideoHub.macNs(m["at"]),
                    started: nowNs())
    s.live = mode == "live"
    s.title = m["title"] as? String ?? ""
    s.dev = VideoHub.num(sid + "@0")
    wants[screen.id] = nil   // позвали из панели — пришёл
    sessions[s.key] = s
    lastUse[screen.id] = nowNs()
    onLog?("видео \(sid): «\((m["title"] as? String) ?? "")» → \(screen.name)")
    open(s.key, list)
  }

  /// Открыть на экране (повтором — пока экран не ответит); сеанса с экраном нет — открыть его.
  private func open(_ k: String, _ list: [Screen]) {
    guard var s = sessions[k], let scr = list.first(where: { $0.id == s.screen }) else { return }
    s.lastOpen = nowNs()
    guard let e = scr.engine, case .running = e.state else { sessions[k] = s; scr.prepare?(); return }
    e.onMovieState = { [weak self] st in self?.screenState(st, screen: scr.id) }
    // адрес раздачи (свой Mac — по адресу, каким его видит экран) с того места, что слышно сейчас
    guard let u = mse.url(host: e.options.host, sid: s.num, from: Double(VideoHub.mediaAt(s, nowNs())) / 1e6, live: s.live) else {
      sessions[k] = s; return
    }
    sessions[k] = s
    e.movieOpen(sid: s.dev, url: u, media: s.media, rate: s.rate, macAt: s.macAt)
  }

  private func engine(_ screen: String, _ list: [Screen]) -> Engine? { list.first { $0.id == screen }?.engine }

  private func stopOnScreen(_ s: Session) {
    lastUse[s.screen] = nowNs()
    guard let e = engine(s.screen, screens()) else { return }
    let num = s.dev
    e.movieStop(sid: num)
    for d in [0.15, 0.5] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { e.movieStop(sid: num) } }   // пакет мог потеряться
  }

  /// Кусок видео — `u32 длина заголовка (LE) | JSON | данные`: YouTube — {t:"append", sid, start, end} и кусок WebM;
  /// PopkaTV — {t:"frame", sid, ms, key, w, h} и кадр H.264 (Annex B).
  private func binary(_ d: Data, from key: ObjectIdentifier) {
    guard d.count >= 4 else { return }
    let n = Int(d[d.startIndex]) | Int(d[d.startIndex + 1]) << 8 | Int(d[d.startIndex + 2]) << 16 | Int(d[d.startIndex + 3]) << 24
    guard n > 0, d.count >= 4 + n,
          let h = try? JSONSerialization.jsonObject(with: d.subdata(in: d.startIndex + 4 ..< d.startIndex + 4 + n)) as? [String: Any],
          let sid = h["sid"] as? String, let v = stores[VideoHub.num(sid)] else { return }
    let body = d.subdata(in: d.startIndex + 4 + n ..< d.endIndex)
    if let mux = v.mux {
      guard (h["t"] as? String) == "frame", let ms = h["ms"] as? Double else { return }
      mux.frame(body, ms: ms, key: (h["key"] as? Bool) ?? false, width: (h["w"] as? Int) ?? 0, height: (h["h"] as? Int) ?? 0)
      return
    }
    v.store.append(body, start: h["start"] as? Double, end: h["end"] as? Double)
  }

  /// Открыть на экране заново с того места, что слышно сейчас (перемотка, смена качества) — новый номер.
  private func reopen(_ k: String, _ list: [Screen]) {
    guard var s = sessions[k] else { return }
    s.opens += 1
    s.dev = VideoHub.num(s.sid + "@" + String(s.opens))
    s.opened = false
    s.said = nil
    s.started = nowNs()
    sessions[k] = s
    onLog?(String(format: "видео %@ → %@: заново с %.1f с", s.sid, s.screen, Double(VideoHub.mediaAt(s, nowNs())) / 1e6))
    open(k, list)
  }

  // MARK: программа → плеер (клавиши Малинки, крышка; docs/VIDEO.md, «Клавиши Малинки»)

  enum Command { case playPause, seek(Double), close }

  /// Видео на экране screen: пауза/плей, перемотка или «закрыть» (пауза в плеере — звук на Mac тоже стоп — и видео с
  /// экрана прочь). Делает плеер — он ведёт видео, экран идёт за его линией времени.
  func control(_ screen: String, _ c: Command) {
    guard let (k, s) = sessions.first(where: { $0.value.screen == screen }) else { return }
    switch c {
    case .playPause:
      send(["t": "playpause", "sid": s.sid, "screen": screen], to: s.client)
      onLog?("видео \(s.sid) → \(screen): пауза/плей — клавишей у Малинки")
    case .seek(let by):
      send(["t": "seek", "sid": s.sid, "screen": screen, "by": by], to: s.client)
      onLog?(String(format: "видео %@ → %@: перемотка на %+.0f с — клавишей у Малинки", s.sid, screen, by))
    case .close:
      send(["t": "pause", "sid": s.sid, "screen": screen], to: s.client)
      sessions[k] = nil
      stopOnScreen(s)
      send(["t": "stopped", "sid": s.sid, "screen": screen, "msg": "закрыто клавишей Esc у Малинки"], to: s.client)
      onLog?("видео \(s.sid) → \(screen): закрыто клавишей Esc у Малинки, в плеере — пауза")
    }
  }

  // MARK: панель — круг ▶ у экрана (docs/APP.md, «Экраны»)

  /// Что идёт на экране — название фильма (пусто — без названия; nil — видео там нет).
  func title(_ screen: String) -> String? { sessions.values.first { $0.screen == screen }?.title }

  /// Позвать фильм из плеера на экран: плееру — want, как его собственный значок, когда экран готов (монитор — когда
  /// стол Mac или телефона с него ушёл и открылся сеанс одной мыши; планшет — сразу, свой тихий сеанс откроет cast).
  func want(_ screen: String) {
    guard !busy.contains(screen) else { return }
    wants[screen] = (nowNs(), false)
    onLog?("видео → \(screen): зову фильм из плеера (панель)")   // плееру — в такт (tick), после state с этим экраном
  }

  /// Видео с экрана — обратно в плеер: экрану stop, плееру stopped без надписи (PopkaTV снова показывает картинку у
  /// себя, звук не прерывается; пауза не нужна). Экран уходит в заставку.
  func giveBack(_ screen: String) {
    wants[screen] = nil
    for (k, s) in sessions where s.screen == screen {
      sessions[k] = nil
      stopOnScreen(s)
      send(["t": "stopped", "sid": s.sid, "screen": screen, "msg": ""], to: s.client)
      onLog?("видео \(s.sid) → \(screen): обратно в плеер (панель)")
    }
  }

  /// Строка плеера в панели: ⏯ (playpause), ⏮ ⏭ (previous, next — серии), место на полосе (seek, секунды) — плееру.
  func filmControl(_ what: String, position: Double? = nil) {
    guard let key = filmClient else { return }
    var m: [String: Any] = ["t": "control", "do": what]
    if let position { m["position"] = position }
    send(m, to: key)
    onLog?("видео: плееру — \(what)" + (position.map { String(format: " %.0f с", $0) } ?? "") + " (панель)")
  }

  private func tryWants(_ list: [Screen]) {
    let now = nowNs()
    for (id, w) in wants {
      if now - w.at > 15_000_000_000 { wants[id] = nil; onLog?("видео → \(id): фильм не пришёл за 15 с — не зову"); continue }
      guard !w.sent, list.contains(where: { $0.id == id }), let key = filmClient else { continue }
      send(["t": "want", "screen": id, "on": true], to: key)
      wants[id] = (w.at, true)
    }
  }

  // MARK: экран → плеер

  private func screenState(_ st: PiLink.MovieState, screen: String) {
    guard let found = sessions.first(where: { $0.value.screen == screen && $0.value.dev == st.sid }) else { return }
    let k = found.key
    var s = found.value
    s.opened = true
    let fresh = s.said.map { $0.state != st.state || (st.state == 2 && $0.media != st.media) } ?? true
    s.said = (st.state, st.media)
    sessions[k] = s
    guard fresh else { return }
    let sec = Double(st.media) / 1e6
    switch st.state {
    case 2: send(["t": "ready", "sid": s.sid, "screen": screen, "media": sec], to: s.client)
    case 3:
      send(["t": "shown", "sid": s.sid, "screen": screen], to: s.client)
      onLog?(String(format: "видео %@ → %@: первый кадр на экране через %.0f мс%@", s.sid, screen, Double(nowNs() - s.started) / 1e6,
                    s.opens > 0 ? " (открыто заново)" : ""))
    case 4: send(["t": "buffering", "sid": s.sid, "screen": screen, "on": true], to: s.client)
    case 5: send(["t": "buffering", "sid": s.sid, "screen": screen, "on": false], to: s.client)
    case 7 where s.rate > 0:   // раздача кончилась (сменилось качество, размер кадра) — открыть заново с того места
      reopen(k, screens())
    case 6:
      sessions[k] = nil
      send(["t": "error", "sid": s.sid, "screen": screen, "msg": st.text], to: s.client)
      onLog?("видео \(s.sid) → \(screen): ошибка — \(st.text)")
    case 8:
      sessions[k] = nil
      send(["t": "stopped", "sid": s.sid, "screen": screen, "msg": "экран убрал видео"], to: s.client)
    default: break
    }
  }

  // MARK: раз в 0,25 с

  private func tick() {
    let now = nowNs()
    let list = screens()
    // экраны появились или пропали — плеерам; видео на пропавшем экране — кончено
    let state = list.map(\.id).joined(separator: ",")
    if state != lastState {
      lastState = state
      let msg = stateMessage(list)
      for (k, c) in clients where c.hello { send(msg, to: k) }
      for (k, s) in sessions where !list.contains(where: { $0.id == s.screen }) {
        sessions[k] = nil
        send(["t": "stopped", "sid": s.sid, "screen": s.screen, "msg": "экран отключился"], to: s.client)
        onLog?("видео \(s.sid) → \(s.screen): экран отключился")
      }
    }
    tryWants(list)
    for (k, var s) in sessions {
      if !s.opened {
        if now - s.started > 20_000_000_000 {   // экран не отозвался за 20 с
          sessions[k] = nil
          send(["t": "error", "sid": s.sid, "screen": s.screen, "msg": "экран не отвечает"], to: s.client)
          continue
        }
        if now - s.lastOpen > 240_000_000 { open(k, list) }   // пакет мог потеряться, сеанс или часы ещё не готовы
      } else if now - s.lastTime > 2_000_000_000 {   // линию — ещё раз (повтор безвреден)
        s.lastTime = now
        sessions[k] = s
        engine(s.screen, list)?.movieTime(sid: s.dev, media: s.media, rate: s.rate, macAt: s.macAt)
      }
    }
    // сеанс только ради видео: 30 с без видео — закрыть
    for scr in list where scr.release != nil && scr.engine != nil {
      if sessions.values.contains(where: { $0.screen == scr.id }) { lastUse[scr.id] = now; continue }
      if now - (lastUse[scr.id] ?? 0) > 30_000_000_000 { scr.release?() }
    }
  }

  // MARK: перевод

  nonisolated static func key(_ sid: String, _ screen: String) -> String { sid + "|" + screen }
  /// Что слышно в момент t (мкс фильма).
  private static func mediaAt(_ s: Session, _ t: UInt64) -> Int64 {
    s.rate <= 0 ? s.media : s.media + (Int64(bitPattern: t) - Int64(bitPattern: s.macAt)) / 1000 * Int64(s.rate) / 1000
  }
  /// Номер видео для экрана — из строки плеера (FNV-1a).
  static func num(_ sid: String) -> UInt32 {
    var h: UInt32 = 2_166_136_261
    for b in sid.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
    return h == 0 ? 1 : h
  }
  private static func us(_ v: Any?) -> Int64 { Int64(((v as? Double) ?? Double((v as? Int) ?? 0)) * 1e6) }
  private static func rate(_ v: Any?) -> Int32 { Int32(max(0, min(16, (v as? Double) ?? Double((v as? Int) ?? 0))) * 1000) }
  private static func macNs(_ v: Any?) -> UInt64 { UInt64(max(0, ((v as? Double) ?? Double((v as? Int) ?? 0)) * 1e6)) }
}

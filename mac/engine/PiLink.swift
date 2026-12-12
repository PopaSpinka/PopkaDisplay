// Связь с приёмником по UDP (Pi или планшет; у планшета ещё провод USB — UsbPipe: есть — всё идёт по нему, пропал —
// снова по Wi-Fi, сеанс тот же): приветствие и режим экрана, сверка часов пингами, кадры пакетами ровным
// темпом, досылка пакетов по NACK (последние 64 кадра хранятся), отчёты приёмника о каждом кадре, просьбы о
// восстановлении. Всё, кроме приветствия и сопряжения, — зашифровано (AES-256-GCM, ключи сеанса из X25519 у Pi и
// P-256 у планшета; docs/PROTOCOL.md).
// Для проверки — нарочная порча: случайные потери, пачки, целиком потерянные кадры (docs/STREAM.md, «Надёжность»).
import CryptoKit
import Darwin
import Foundation

struct OutFrame {
  let seq: UInt32
  let flags: UInt8
  let displayNs: UInt64
  let data: Data
  let sent: (UInt64, UInt64) -> Void   // начало и конец отправки
}

final class PiLink: @unchecked Sendable {
  let fd: Int32
  private var peer = sockaddr_in()   // приёмник; сокет не привязан к пути — каждый пакет идёт по нынешнему лучшему
  let address: String
  let host: String
  let curve: Curve                     // вид ключей: X25519 — Pi, P-256 — планшет
  private(set) var session = UInt16.random(in: 1...UInt16.max)
  var rateMbps = 400.0
  var onMode: ((PiMode) -> Void)?
  var onRecover: ((UInt32, Bool) -> Void)?     // кадр потерян; true — нужен опорный (распаковщик начал заново)
  var onPiRestarted: (() -> Void)?             // Pi перезапустился посреди сеанса — ключи уже новые
  var onReport: ((PiReport) -> Void)?
  var onShapeNeed: ((UInt32) -> Void)?
  var onCursorShown: ((UInt32, Double) -> Void)?   // номер положения курсора, обновление монитора Pi (часы Mac, нс)
  var onBrightness: ((Int, Bool) -> Void)?          // яркость монитора, %; false — монитор не отвечает по DDC/CI
  var onMouse: ((PiMouse.Msg, UInt64?) -> Void)?    // мышь Pi; когда случилось — в часах Mac (nil — часы не сверены)
  var onKey: ((PiKeyboard.Msg, UInt64?) -> Void)?   // клавиатура Pi — так же
  var onInputDevices: (([PiInputDevice]) -> Void)?  // что подключено к Pi
  var onWallAck: ((UInt32, [Int]) -> Void)?        // обои: номер и каких кусков у Pi нет (пусто — всё есть)
  var onTouch: ((TabletTouch.Msg) -> Void)?         // касание планшета
  var onDevice: ((String) -> Void)?                 // серийный номер планшета (по нему — провод USB)
  var onPath: ((String) -> Void)?                   // путь сменился: провод USB или Wi-Fi
  var onAudioNack: ((UInt32, Int) -> Void)?         // звук: каких кусков нет (первый, сколько)
  var onAudioStat: ((AudioRelay.PiStat) -> Void)?   // звук: запас на Pi
  var onMovieState: ((MovieState) -> Void)?          // видео на экран: что с ним (docs/VIDEO.md)
  var onMacWant: ((MacWant) -> Void)?                // на Pi нажали F2 или замочек (повторы — мимо)
  private var macWantLast = (seq: UInt32(0), ns: UInt64(0))
  private(set) var lastHeardNs: UInt64 = 0

  // Шифрование: разовый ключ сеанса, ключи в обе стороны, номер исходящего пакета.
  private let crypt = NSLock()
  private var eph: AgreementKey
  private var tx: Aead?, rx: Aead?
  private var txCounter: UInt64 = 0
  private(set) var secure = false
  private var sessionPiE: Data?                 // разовый ключ Pi, из которого ключи сеанса
  private(set) var piKey: Data?                 // постоянный ключ Pi (из Mode)
  var forcePairing = false                      // Hello с просьбой сопрячь заново (ключ Pi нам не известен)
  var inputOnly = false                         // Hello: сеанс только для мыши и клавиатуры Pi — монитор не будить
  var onNeedPairing: ((PiMode) -> Void)?        // Pi нас не знает (или мы его) — нужно сопряжение
  var onPairCode: (() -> Void)?                 // Pi показал код — спросить человека
  var onPaired: (() -> Void)?                   // сопряжено — дальше новый сеанс
  var onPairFailed: ((String) -> Void)?
  private struct Pairing {
    var stage = 0                               // 0 просим, 1 ключ отдан, 2 ждём код, 3 подтверждение отдано
    var commit: Data?
    let e: AgreementKey
    var code = "", confirm = Data()
    var wrong = 0
    let piKey: Data, mode: PiMode
  }
  private var pairing: Pairing?
  private var lastMode: (PiMode, Data)?
  private var needPairingSaid = false

  /// Порча для проверки: % случайно выброшенных пакетов; раз в burstEvery с — пачка из burstLen пакетов подряд;
  /// раз в killEvery с — кадр целиком, вместе с досылками; раз в stallEvery с — отправка стоит stallMs мс, потом
  /// накопленное уходит подряд (как провал эфира Wi-Fi: Mac не может передавать).
  var lossPercent = 0.0, burstEvery = 0.0, burstLen = 0, killEvery = 0.0, stallEvery = 0.0, stallMs = 0.0
  /// Порча для проверки: раз в muteEvery с Mac молчит muteMs мс совсем (и сверка часов, и курсор) — как пропал Wi-Fi.
  var muteEvery = 0.0, muteMs = 0.0
  private var nextMute: UInt64 = 0, muteUntil: UInt64 = 0
  private var nextStall: UInt64 = 0
  struct Counters { var nacks = 0, retx = 0, dropped = 0, killed = 0 }
  private var counters = Counters()

  private let rxLock = NSLock()                     // приём — из двух потоков (Wi-Fi и провод), разбор — по одному
  private let pathLock = NSLock()
  private var usb: UsbPipe?                         // провод, по которому идёт сеанс
  private var usbTry: UsbPipe?                      // открыт, но планшет по нему ещё не ответил — по нему только пинги
  var viaUsb: Bool { pathLock.lock(); defer { pathLock.unlock() }; return usb != nil }

  private let lock = NSLock()
  private var pings: [(t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64)] = []
  private let cond = NSCondition()
  private var queue: [OutFrame] = []
  private var retx: [(seq: UInt32, idx: Int)] = []
  private var ring = [OutFrame?](repeating: nil, count: 64)   // отправленные — для досылки
  private var pingTimer: DispatchSourceTimer?
  private var closed = false
  private var pkt = [UInt8](repeating: 0, count: Proto.videoHeader + Proto.payload)
  private var nextBurst: UInt64 = 0, burstLeft = 0, nextKill: UInt64 = 0, killSeq: UInt32? = nil

  /// iface — только через этот интерфейс (проверка: «en0» — Wi-Fi, когда провод — главный путь; docs/CABLE.md).
  init(host: String, curve: Curve = .x25519, iface: String = "") throws {
    self.curve = curve
    eph = AgreementKey(curve)
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_DGRAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(Proto.port), &hints, &res) == 0, let ai = res else {
      throw NSError(domain: "popkad", code: 1, userInfo: [NSLocalizedDescriptionKey: L("can't find \(host)", "не найти \(host)")])
    }
    defer { freeaddrinfo(res) }
    var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
    address = String(cString: name)
    self.host = host
    fd = socket(AF_INET, SOCK_DGRAM, 0)
    var big: Int32 = 8 << 20
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
    var tos: Int32 = 0xB8   // DSCP EF — для Wi-Fi это очередь «голос/видео» (WMM)
    setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
    if !iface.isEmpty {
      var idx = if_nametoindex(iface)
      setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
    }
    // без connect(): привязанный к пути сокет держал адрес Mac, с которого начался сеанс, — воткнули провод USB к Pi,
    // а сеанс оставался на Wi-Fi; выдернули — Pi слал на пропавший адрес (docs/CABLE.md). Путь выбирается на каждый
    // пакет, Pi отвечает туда, откуда пришёл последний расшифрованный.
    guard ai.pointee.ai_addrlen == socklen_t(MemoryLayout<sockaddr_in>.size) else {
      throw NSError(domain: "popkad", code: 2, userInfo: [NSLocalizedDescriptionKey: L("not IPv4: \(host)", "не IPv4: \(host)")])
    }
    peer = ai.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
  }

  func start() {
    let rx = Thread { [unowned self] in self.receiveLoop() }
    rx.qualityOfService = .userInteractive
    rx.start()
    let tx = Thread { [unowned self] in self.sendLoop() }
    tx.qualityOfService = .userInteractive
    tx.start()
    // часы: 30 пингов сразу, потом 50 в секунду
    DispatchQueue.global(qos: .userInteractive).async { [self] in for _ in 0..<30 { ping(); usleep(3000) } }
    let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
    t.schedule(deadline: .now() + 0.1, repeating: .milliseconds(20))
    t.setEventHandler { [unowned self] in self.ping() }
    t.resume()
    pingTimer = t
  }

  func takeCounters() -> Counters { cond.lock(); defer { counters = Counters(); cond.unlock() }; return counters }

  private func head(_ b: inout Bytes, _ t: Proto.T, flags: UInt8 = 0) {
    b.u32(Proto.magic); b.u8(t.rawValue); b.u8(flags); b.u16(session)
  }
  private func sendClear(_ b: Bytes) {
    crypt.lock(); let muted = nowNs() < muteUntil; crypt.unlock()
    if muted { return }   // нарочное молчание — и «я здесь» тоже
    b.b.withUnsafeBytes { transmit($0) }
  }

  /// Пакет — приёмнику: по проводу, если сеанс идёт по нему, иначе по Wi-Fi; провод на пробе — ещё и пинги с приветствием.
  private func transmit(_ o: UnsafeRawBufferPointer) {
    pathLock.lock(); let u = usb, t = usbTry; pathLock.unlock()
    if let u { u.write(o); return }
    var to = peer
    let len = socklen_t(MemoryLayout<sockaddr_in>.size)
    while withUnsafePointer(to: &to, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, o.baseAddress, o.count, 0, $0, len) } }) < 0 {
      if errno == ENOBUFS { usleep(50) } else { break }
    }
    if let t, o.count > 4, o[4] == Proto.T.ping.rawValue || o[4] == Proto.T.hello.rawValue { t.write(o) }
  }

  /// Провод USB до планшета — сначала на пробу: по нему пинги (и приветствие), сеанс — по Wi-Fi. Планшет ответил по
  /// проводу (значит, его приложение провод читает) — дальше всё по проводу; сеанс тот же: планшет отвечает туда,
  /// откуда пришёл последний расшифрованный пакет. Провод оборвался — снова по Wi-Fi.
  func attachUsb(_ p: UsbPipe) {
    p.onPacket = { [weak self, weak p] b, t in self?.fromUsb(p, b, t) }
    p.onClose = { [weak self, weak p] why in
      guard let self else { return }
      self.pathLock.lock()
      let was = self.usb === p
      if was { self.usb = nil }
      if self.usbTry === p { self.usbTry = nil }
      self.pathLock.unlock()
      if was { self.onPath?("Wi‑Fi (\(why))") }
    }
    pathLock.lock(); let old = usbTry; usbTry = p; pathLock.unlock()
    if let old, old !== p { old.close("провод: заменён") }
    if !secure { hello() }
  }

  private func fromUsb(_ p: UsbPipe?, _ b: UnsafeRawBufferPointer, _ t: UInt64) {
    pathLock.lock()
    let promote = p != nil && usbTry === p
    if promote { usb = p; usbTry = nil; p?.confirmed = true }
    pathLock.unlock()
    if promote { onPath?("провод USB") }
    received(b, t)
  }

  private func received(_ b: UnsafeRawBufferPointer, _ t: UInt64) {
    guard b.count >= 8, b.count <= 2048 else { return }
    rxLock.lock(); onPacket(Array(b), b.count, t); rxLock.unlock()
  }
  private func send(_ b: Bytes) { b.b.withUnsafeBytes { sealAndSend($0) } }

  /// Зашифрованное: заголовок (открыт) | номер | тело | метка; заголовок и номер — в подписи (AAD).
  private func sealAndSend(_ msg: UnsafeRawBufferPointer) {
    crypt.lock()
    guard secure, let tx, msg.count >= 8 else { crypt.unlock(); return }
    if muteEvery > 0 {
      let t = nowNs()
      if nextMute == 0 { nextMute = t + UInt64(muteEvery * 1e9) }
      if t >= nextMute { muteUntil = t + UInt64(muteMs * 1e6); nextMute = t + UInt64(muteEvery * 1e9) }
      if t < muteUntil { crypt.unlock(); return }
    }
    txCounter += 1
    var out = [UInt8](repeating: 0, count: 16)
    out.withUnsafeMutableBytes { o in
      memcpy(o.baseAddress!, msg.baseAddress!, 8)
      o.storeBytes(of: txCounter.littleEndian, toByteOffset: 8, as: UInt64.self)
    }
    let sealed = out.withUnsafeBytes { aad in tx.seal(txCounter, aad: aad, plain: UnsafeRawBufferPointer(rebasing: msg[8...])) }
    crypt.unlock()
    out.append(contentsOf: sealed)
    out.withUnsafeBytes { transmit($0) }
  }

  /// «Я здесь» (открыто): версия, постоянный и разовый ключи Mac, имя Mac.
  func hello() {
    var b = Bytes(); head(&b, .hello, flags: (forcePairing ? 1 : 0) | (inputOnly ? 2 : 0)); b.u32(curve.version)
    crypt.lock(); let e = eph.publicKey; crypt.unlock()
    b.b.append(contentsOf: PDCrypto.identity(curve).publicKey)
    b.b.append(contentsOf: e)
    var name = Array((Host.current().localizedName ?? "Mac").utf8)
    while name.count > 32 { name.removeLast(); while let l = name.last, l & 0xC0 == 0x80 { name.removeLast() } }
    b.u8(UInt8(name.count))
    b.b.append(contentsOf: name + [UInt8](repeating: 0, count: 32 - name.count))
    sendClear(b)
  }
  /// Пока, Pi (sleep — Mac засыпает: Pi покажет «Mac спит»).
  func bye(sleep: Bool = false) { var b = Bytes(); head(&b, .bye, flags: sleep ? 1 : 0); send(b) }
  private func ping() { guard secure else { return }; var b = Bytes(); head(&b, .ping); b.u64(nowNs()); send(b) }

  /// Новый сеанс: новый номер и разовый ключ (после сопряжения или когда ключ Pi нам не известен).
  func rekey() {
    crypt.lock()
    session = UInt16.random(in: 1...UInt16.max)
    eph = AgreementKey(curve)
    secure = false; tx = nil; rx = nil; txCounter = 0
    needPairingSaid = false
    crypt.unlock()
  }

  // MARK: сопряжение — Pi показывает код, человек вводит его здесь

  func startPairing() {
    crypt.lock()
    guard let (m, k) = lastMode else { crypt.unlock(); return }
    pairing = Pairing(e: AgreementKey(curve), piKey: k, mode: m)
    crypt.unlock()
    pairStep()
  }

  /// Повтор текущего шага, пока Pi не ответил (UDP теряет), — раз в 300 мс.
  private func pairStep() {
    crypt.lock()
    guard let p = pairing else { crypt.unlock(); return }
    var b = Bytes()
    switch p.stage {
    case 0: head(&b, .pairStart)
    case 1: head(&b, .pairKey); b.b.append(contentsOf: p.e.publicKey)
    case 3: head(&b, .pairConfirm); b.b.append(contentsOf: PDCrypto.hmac(p.confirm, "mac ok"))
    default: crypt.unlock(); return
    }
    crypt.unlock()
    sendClear(b)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.pairStep() }
  }

  /// Код, который человек прочитал на мониторе Pi. false — не совпал (третий раз — сопряжение прервано).
  func submitCode(_ text: String) -> Bool {
    let digits = text.filter(\.isNumber)
    crypt.lock()
    guard var p = pairing, p.stage == 2 else { crypt.unlock(); return false }
    if digits != p.code {
      p.wrong += 1
      pairing = p.wrong >= 3 ? nil : p
      crypt.unlock()
      if p.wrong >= 3 { cancelPairing(); onPairFailed?(L("The code didn't match three times — pairing stopped", "код трижды не совпал — сопряжение прервано")) }
      return false
    }
    p.stage = 3
    pairing = p
    crypt.unlock()
    pairStep()
    return true
  }

  func cancelPairing() {
    crypt.lock(); pairing = nil; crypt.unlock()
    var b = Bytes(); head(&b, .pairAbort); sendClear(b)
  }

  private func onPairMessage(_ type: Proto.T, _ v: Data, ok: UInt8) {
    crypt.lock()
    guard var p = pairing else { crypt.unlock(); return }
    switch (type, p.stage) {
    case (.pairCommit, 0):
      p.commit = v; p.stage = 1; pairing = p
      crypt.unlock(); pairStep(); return
    case (.pairReveal, 1):
      let me = PDCrypto.identity(curve)
      let promised = PDCrypto.sha256(Data(curve.label("commit").utf8) + v)
      guard promised == p.commit, let d1 = p.e.dh(v), let d2 = me.dh(p.piKey) else {
        pairing = nil; crypt.unlock()
        onPairFailed?(L("The Raspberry Pi's key didn't match the promised one — pairing stopped", "ключ Малинки не совпал с обещанным — сопряжение прервано"))
        return
      }
      let tr = Data(curve.label("pair").utf8) + me.publicKey + p.piKey + p.e.publicKey + v
      let k = PDCrypto.hkdf(d1 + d2, salt: PDCrypto.sha256(tr), info: "pair", count: 36)
      let n = k.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
      p.code = String(format: "%06u", n % 1_000_000)
      p.confirm = k.subdata(in: 4..<36)
      p.stage = 2; pairing = p
      crypt.unlock()
      onPairCode?()
    case (.pairDone, 3):
      if ok == 1 && v == PDCrypto.hmac(p.confirm, "pi ok") {
        pairing = nil
        crypt.unlock()
        PairedStore.shared.add(.init(key: PDCrypto.hex(p.piKey), name: host, monitor: p.mode.name, host: host))
        onPaired?()
      } else {
        pairing = nil; crypt.unlock()
        onPairFailed?(L("The Raspberry Pi didn't accept pairing", "Малинка не приняла сопряжение"))
      }
    default:
      crypt.unlock()
    }
  }

  /// Mode: ключи Pi; Pi нас знает и мы его — ключи сеанса, иначе — сопряжение.
  private func gotMode(_ m: PiMode, status: UInt8, piS: Data, piE: Data) {
    crypt.lock()
    lastMode = (m, piS)
    piKey = piS
    var restarted = false
    if secure {
      if piE == sessionPiE { crypt.unlock(); onMode?(m); return }
      // Разовый ключ Pi сменился посреди сеанса — Pi перезапустился и на наш Hello вывел ключи заново. Старыми ключами
      // он нас больше не прочтёт (было: Mac слал, Pi всё выбрасывал, а Mode на Hello держал связь «живой») — ключи
      // сеанса заново, из нового ключа. Чужой Mode с выдуманным ключом лишь собьёт сеанс до следующего Mode Pi (1 с).
      secure = false
      restarted = true
    }
    let known = PairedStore.shared.find(piS) != nil
    let me = PDCrypto.identity(curve)
    if status == 0 && known && !forcePairing, let d1 = eph.dh(piE), let d2 = me.dh(piS) {
      var sess = session.littleEndian
      let tr = Data(curve.label("session").utf8) + me.publicKey + piS + eph.publicKey + piE + Data(bytes: &sess, count: 2)
      let k = PDCrypto.hkdf(d1 + d2, salt: PDCrypto.sha256(tr), info: "keys", count: 64)
      tx = Aead(key: k.prefix(32), dir: 1)
      rx = Aead(key: k.subdata(in: 32..<64), dir: 2)
      txCounter = 0
      secure = true
      sessionPiE = piE
      crypt.unlock()
      DispatchQueue.global(qos: .userInteractive).async { [self] in for _ in 0..<30 { ping(); usleep(3000) } }   // часы — сразу
      if restarted { onPiRestarted?() }
      onMode?(m)
      return
    }
    if status == 0 && !known && !forcePairing {
      // Pi нас знает, а мы его — нет (стёрли список): сопрячь заново, новым сеансом с просьбой
      forcePairing = true
      crypt.unlock()
      rekey()
      hello()
      return
    }
    let say = !needPairingSaid
    needPairingSaid = true
    crypt.unlock()
    if say { onNeedPairing?(m) }
  }

  /// Яркость монитора, % — Pi ставит её по DDC/CI и отвечает, что вышло.
  /// Кусок звука: номер, кадров, 24 бита стерео (кадры × 6 байт); retx — дослан по дозапросу.
  func sendAudio(seq: UInt32, frames: Int, s24: [UInt8], retx: Bool) {
    var b = Bytes(); head(&b, .audio)
    b.u32(seq); b.u16(UInt16(frames)); b.u8(1); b.u8(retx ? 1 : 0)
    b.b.append(contentsOf: s24)
    send(b)
  }

  /// Как повёрнут монитор (по часовой, градусы): Pi поворачивает свой курсор и свои экраны; координаты курсора и мыши —
  /// как видит человек (повёрнутые), картинка уже повёрнута Mac.
  /// autoRotate — планшету: поворачиваться по датчику (флаг 1; Pi его не смотрит).
  func sendView(rotation: Int, autoRotate: Bool = false) {
    var b = Bytes(); head(&b, .view)
    b.u16(UInt16(rotation)); b.u16(autoRotate ? 1 : 0); b.u32(0)
    send(b)
  }

  // MARK: видео на экран (docs/VIDEO.md)

  /// Что с видео на экране: state — 1 открываю, 2 готов кадр media, 3 первый кадр на экране, 4 не успеваю, 5 снова
  /// успеваю, 6 ошибка (text), 7 конец файла, 8 убрано. media — мкс.
  struct MovieState { let sid: UInt32; let state: UInt8; let media: Int64; let text: String }

  /// Открыть видео по адресу; линия времени: в момент at (часы экрана, нс) слышен кадр media (мкс), rate — тысячные.
  func sendMovieOpen(sid: UInt32, url: String, media: Int64, rate: Int32, at: UInt64) {
    let u = Array(url.utf8.prefix(1100))
    var b = Bytes(); head(&b, .movieOpen)
    b.u32(sid); b.u32(UInt32(bitPattern: rate)); b.u64(UInt64(bitPattern: media)); b.u64(at)
    b.u16(UInt16(u.count)); b.u16(0); b.u32(0)
    b.b.append(contentsOf: u)
    send(b)
  }
  func sendMovieTime(sid: UInt32, media: Int64, rate: Int32, at: UInt64) {
    var b = Bytes(); head(&b, .movieTime)
    b.u32(sid); b.u32(UInt32(bitPattern: rate)); b.u64(UInt64(bitPattern: media)); b.u64(at)
    send(b)
  }
  func sendMovieStop(sid: UInt32) {
    var b = Bytes(); head(&b, .movieStop)
    b.u32(sid); b.u32(0)
    send(b)
  }


  /// Что просит Pi (docs/PHONE.md, «F1 и F2», «Замочек»): F2 — стол Mac на монитор, замочек — запереть Mac, монитор —
  /// на заставку.
  enum MacWant: UInt8 { case desk = 0, lock = 1 }

  /// F1, F2 и замочек клавиатуры Pi переключают монитор (docs/PHONE.md, «F1 и F2»): F1 — стол телефона, F2 — стол Mac,
  /// замочек — заставка.
  func sendSwitchKeys(_ on: Bool) {
    var b = Bytes(); head(&b, .switchKeys)
    b.u8(on ? 1 : 0); for _ in 0..<7 { b.u8(0) }
    send(b)
  }


  /// Выключить Малинку (настройки, «Выключить Малинку»): она завершит систему. Трижды — пакет может потеряться.
  func sendPowerOff() {
    var b = Bytes(); head(&b, .powerOff)
    for _ in 0..<8 { b.u8(0) }
    send(b)
    for ms in [30, 100] { DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in self?.send(b) } }
  }

  func sendBrightness(_ percent: Int) {
    var b = Bytes(); head(&b, .brightness)
    b.u8(UInt8(clamping: percent)); b.u8(0); b.u8(0); b.u8(0)
    send(b)
  }

  /// Курсор — мимо очереди кадров: маленький пакет уходит сразу.
  /// Курсор: piOwns — на мониторе Pi и его ведёт мышь Pi (Pi рисует своё место, начиная с x, y — места после пакета
  /// мыши mouseSeq; пакеты новее Pi досчитывает сам); speed, accel — как мышь Pi разгоняется; scale — пикселей
  /// монитора Pi в точке Mac.
  func sendCursor(seq: UInt32, x: Int, y: Int, shape: UInt32, visible: Bool, t: UInt64,
                  piOwns: Bool, mouseSeq: UInt32, speed: Double, accel: Bool, scale: Double) {
    var b = Bytes(); head(&b, .cursor)
    b.u32(seq)
    b.u16(UInt16(bitPattern: Int16(clamping: x))); b.u16(UInt16(bitPattern: Int16(clamping: y)))
    b.u32(shape); b.u8(visible ? 1 : 0); b.u8((piOwns ? 1 : 0) | (accel ? 2 : 0)); b.u8(0); b.u8(0); b.u64(t)
    b.u16(UInt16(clamping: Int((speed * 1000).rounded()))); b.u16(UInt16(clamping: Int((scale * 1000).rounded())))
    b.u32(mouseSeq)
    send(b)
  }

  /// Что делать с монитором без трансляции — Pi запомнит (в начале картинки и при каждой перемене в настройках).
  func sendIdle(_ i: PiIdle) {
    var b = Bytes(); head(&b, .idle)
    b.u8(i.dim ? 1 : 0); b.u8(UInt8(max(0, min(100, i.percent)))); b.u16(0)
    b.u32(UInt32(bitPattern: Int32(max(-1, i.delay))))
    send(b)
  }

  /// Обои — куски опорного кадра (indices — какие; nil — все), ровным темпом ~24 Мбит/с, чтобы не теснить кадры.
  /// Зовётся не из потока отправки кадров: ждёт между кусками.
  func sendWall(id: UInt32, data: Data, indices: [Int]? = nil) {
    let cnt = max(1, (data.count + Proto.payload - 1) / Proto.payload)
    let start = nowNs()
    for (k, i) in (indices ?? Array(0..<cnt)).enumerated() where i < cnt {
      if k > 0 { waitUntilNs(start + UInt64(k) * 400_000) }
      var b = Bytes(); head(&b, .wall)
      b.u32(id); b.u16(UInt16(i)); b.u16(UInt16(cnt)); b.u32(UInt32(data.count))
      b.b.append(contentsOf: data[(i * Proto.payload)..<min(data.count, (i + 1) * Proto.payload)])
      send(b)
    }
  }

  /// Форма курсора — кусками по 1200 байт.
  func sendShape(id: UInt32, w: Int, h: Int, hotX: Int, hotY: Int, argb: [UInt8]) {
    let chunks = max(1, (argb.count + Proto.payload - 1) / Proto.payload)
    for c in 0..<chunks {
      var b = Bytes(); head(&b, .shape)
      b.u32(id); b.u16(UInt16(w)); b.u16(UInt16(h))
      b.u16(UInt16(bitPattern: Int16(clamping: hotX))); b.u16(UInt16(bitPattern: Int16(clamping: hotY)))
      b.u16(UInt16(c)); b.u16(UInt16(chunks))
      b.b.append(contentsOf: argb[(c * Proto.payload)..<min(argb.count, (c + 1) * Proto.payload)])
      send(b)
    }
  }

  func enqueue(_ f: OutFrame) {
    cond.lock(); if !closed { queue.append(f); cond.signal() }; cond.unlock()   // закрыта (Bye ушёл) — кадр не нужен
  }

  /// Сдвиг часов Pi относительно Mac (нс, Pi = Mac + сдвиг) около момента t: пинг с наименьшим кругом в окне ±1 с.
  func offset(at t: UInt64, window: UInt64 = 1_000_000_000) -> Double? {
    lock.lock(); defer { lock.unlock() }
    var best = Double.infinity, off: Double?
    for p in pings.reversed() {
      if p.t1 > t &+ window { continue }
      if p.t1 &+ window < t { break }
      let rtt = Double(p.t4 - p.t1) - Double(p.t3 &- p.t2)
      if rtt < best { best = rtt; off = ((Double(p.t2) - Double(p.t1)) + (Double(p.t3) - Double(p.t4))) / 2 }
    }
    return off
  }

  /// Время туда-обратно до приёмника, мс: медиана пингов за последнюю секунду (nil — пингов не было).
  func rttMs() -> Double? {
    let now = nowNs()
    lock.lock(); defer { lock.unlock() }
    let r = pings.reversed().prefix { now &- $0.t4 < 1_000_000_000 }.map { (Double($0.t4 - $0.t1) - Double($0.t3 &- $0.t2)) / 1e6 }.sorted()
    return r.isEmpty ? nil : r[r.count / 2]
  }

  /// Сдвиг часов для разбора после прогона: по каждой секунде — пинг с наименьшим кругом, берётся лучший из ±1 с.
  func offsetLookup() -> (UInt64) -> Double? {
    lock.lock(); let ps = pings; lock.unlock()
    var best: [Int64: (rtt: Double, off: Double)] = [:]
    for p in ps {
      let k = Int64(p.t1 / 1_000_000_000)
      let rtt = Double(p.t4 - p.t1) - Double(p.t3 &- p.t2)
      if rtt < best[k]?.rtt ?? .infinity { best[k] = (rtt, ((Double(p.t2) - Double(p.t1)) + (Double(p.t3) - Double(p.t4))) / 2) }
    }
    return { t in
      let k = Int64(t / 1_000_000_000)
      return (k - 1...k + 1).compactMap { best[$0] }.min { $0.rtt < $1.rtt }?.off
    }
  }

  /// Закрыть связь: потоки выходят, сокет закрыт. Связь одноразовая — новый сеанс, новый PiLink.
  func close() {
    cond.lock(); closed = true; queue.removeAll(); retx.removeAll(); cond.broadcast(); cond.unlock()
    pingTimer?.cancel()
    pingTimer = nil
    shutdown(fd, SHUT_RDWR)
    Darwin.close(fd)
  }

  private func receiveLoop() {
    var buf = [UInt8](repeating: 0, count: 2048)
    while true {
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      if poll(&pfd, 1, 200) <= 0 { cond.lock(); let c = closed; cond.unlock(); if c { return }; continue }
      var from = sockaddr_in()
      var fl = socklen_t(MemoryLayout<sockaddr_in>.size)
      let n = buf.withUnsafeMutableBytes { b in
        withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, b.count, MSG_DONTWAIT, $0, &fl) } }
      }
      let t4 = nowNs()
      if n >= 0, from.sin_addr.s_addr != peer.sin_addr.s_addr || from.sin_port != peer.sin_port { continue }   // не от приёмника
      guard n >= 8 else { cond.lock(); let c = closed; cond.unlock(); if c { return }; continue }
      rxLock.lock(); onPacket(buf, n, t4); rxLock.unlock()
    }
  }

  /// Пакет от приёмника — по Wi-Fi или по проводу (под rxLock).
  private func onPacket(_ buf: [UInt8], _ n: Int, _ t4: UInt64) {
      guard buf.withUnsafeBytes({ $0.u32(0) }) == Proto.magic, let type = Proto.T(rawValue: buf[4]),
            buf.withUnsafeBytes({ $0.u16(6) }) == session else { return }
      switch type {
      case .mode where n >= 35 + 2 * curve.keyLen:
        lastHeardNs = t4
        let L = curve.keyLen
        buf.withUnsafeBytes { p in
          let nameBytes = (0..<14).map { p[20 + $0] }.prefix { $0 != 0 }
          let m = PiMode(width: Int(p.u16(8)), height: Int(p.u16(10)), refreshHz: Double(p.u32(12)) / 1e6,
                         mmW: Int(p.u16(16)), mmH: Int(p.u16(18)), name: String(decoding: nameBytes, as: UTF8.self))
          gotMode(m, status: p[34], piS: Data(p[35..<(35 + L)]), piE: Data(p[(35 + L)..<(35 + 2 * L)]))
        }
        return
      case .pairCommit where n >= 40:
        onPairMessage(type, Data(buf[8..<40]), ok: 0); return
      case .pairReveal where n >= 8 + curve.keyLen:
        onPairMessage(type, Data(buf[8..<(8 + curve.keyLen)]), ok: 0); return
      case .pairDone where n >= 41:
        onPairMessage(type, Data(buf[9..<41]), ok: buf[8]); return
      default: break
      }
      // зашифрованное: заголовок | номер | тело | метка
      guard n >= 8 + 24 else { return }
      crypt.lock()
      let r = rx
      crypt.unlock()
      guard let r else { return }
      let counter = buf.withUnsafeBytes { $0.u64(8) }
      guard let body = r.open(counter, aad: Data(buf[0..<16]), sealed: Data(buf[16..<n])) else { return }
      var plain = Array(buf[0..<8]) + body
      let pn = plain.count
      lastHeardNs = t4
      plain.withUnsafeBytes { p in
        let n = pn
        let sess = session
        switch type {
        case .pong where n >= 32:
          lock.lock(); pings.append((p.u64(8), p.u64(16), p.u64(24), t4)); lock.unlock()
        case .recover where n >= 12 && sess == session:
          onRecover?(p.u32(8), p[5] & 1 != 0)
        case .nack where n >= 16 && sess == session:
          let seq = p.u32(8), count = Int(p.u16(12))
          var idx: [(UInt32, Int)] = []
          cond.lock()
          counters.nacks += 1
          if let f = ring[Int(seq % 64)], f.seq == seq {
            let cnt = max(1, (f.data.count + Proto.payload - 1) / Proto.payload)
            for r in 0..<min(count, (n - 16) / 4) {
              let first = Int(p.u16(16 + r * 4)), len = Int(p.u16(18 + r * 4))
              let range = len == 0 ? 0..<cnt : first..<min(cnt, first + len)
              for i in range { idx.append((seq, i)) }
            }
            retx.append(contentsOf: idx.map { (seq: $0.0, idx: $0.1) })
            cond.signal()
          }
          cond.unlock()
        case .shapeNeed where n >= 12 && sess == session:
          onShapeNeed?(p.u32(8))
        case .keys where n >= 24 && sess == session:
          let k = PiKeyboard.Msg(seq: p.u32(8), code: Int(p.u16(12)), value: Int(p[14]), apple: p[15] & 1 != 0, tPi: p.u64(16))
          let off = offset(at: t4)
          onKey?(k, off.map { UInt64(max(0, Double(k.tPi) - $0)) })
        case .mouse where n >= 40 && sess == session:
          let i16 = { (o: Int) in Int(Int16(bitPattern: p.u16(o))) }
          let m = PiMouse.Msg(seq: p.u32(8), dx: i16(12), dy: i16(14), wheel: i16(16), hwheel: i16(18),
                              buttons: p[20], tPi: p.u64(24),
                              own: p[21] & 1 != 0, x: i16(32), y: i16(34), ex: i16(36), ey: i16(38), flags: p[21])
          let off = offset(at: t4)
          onMouse?(m, off.map { UInt64(max(0, Double(m.tPi) - $0)) })
        case .inputDevs where n >= 12 && sess == session:
          var list: [PiInputDevice] = []
          for i in 0..<min(Int(p[8]), (n - 12) / 44) {
            let o = 12 + i * 44
            let name = String(decoding: (0..<40).map { p[o + 4 + $0] }.prefix { $0 != 0 }, as: UTF8.self)
            if let kind = PiInputDevice.Kind(rawValue: p[o]) {
              list.append(PiInputDevice(kind: kind, bus: Int(p[o + 1]), vendor: Int(p.u16(o + 2)), name: name))
            }
          }
          onInputDevices?(list)
        case .wallAck where n >= 14 && sess == session:
          let missing = (0..<min(Int(p.u16(12)), (n - 14) / 2)).map { Int(p.u16(14 + $0 * 2)) }
          onWallAck?(p.u32(8), missing)
        case .touch where n >= 32 && sess == session:
          if let k = TabletTouch.Kind(rawValue: p[12]) {
            let i16 = { (o: Int) in Int(Int16(bitPattern: p.u16(o))) }
            onTouch?(TabletTouch.Msg(seq: p.u32(8), kind: k, phase: p[13], x: i16(14), y: i16(16), dx: i16(18), dy: i16(20)))
          }
        case .macWant where n >= 16 && sess == session:
          // копия (Pi шлёт трижды тем же номером за 10 мс); номер — не «растёт»: перезапущенная Малинка начнёт с 1
          let seq = p.u32(8), now = nowNs()
          if seq == macWantLast.seq, now - macWantLast.ns < 1_000_000_000 { break }
          macWantLast = (seq, now)
          if let w = MacWant(rawValue: p[12]) { onMacWant?(w) }
        case .brightness where n >= 12 && sess == session:
          onBrightness?(Int(p[8]), p[9] != 0)
        case .audioNack where n >= 16 && sess == session:
          onAudioNack?(p.u32(8), Int(p.u16(12)))
        case .audioStat where n >= 32 && sess == session:
          onAudioStat?(AudioRelay.PiStat(fill: Int(Int32(bitPattern: p.u32(8))), alsa: Int(p.u32(12)), played: Int(p.u32(16)),
                                         gaps: Int(p.u32(20)), late: Int(p.u32(24)), underruns: Int(p.u32(28))))
        case .movieState where n >= 24 && sess == session:
          let len = min(Int(p[13]), n - 24)
          onMovieState?(MovieState(sid: p.u32(8), state: p[12], media: Int64(bitPattern: p.u64(16)),
                                   text: String(decoding: (0..<len).map { p[24 + $0] }, as: UTF8.self)))
        case .device where n >= 9 && sess == session:
          let len = min(Int(p[8]), n - 9)
          onDevice?(String(decoding: (0..<len).map { p[9 + $0] }, as: UTF8.self))
        case .cursorShown where n >= 28 && sess == session:
          if let off = offset(at: t4) { onCursorShown?(p.u32(8), Double(p.u64(20)) - off) }
        case .report where n >= 56 && sess == session:
          if let st = PiStatus(rawValue: p[12]) {
            onReport?(PiReport(frame: p.u32(8), status: st, first: p.u64(16), complete: p.u64(24), decoded: p.u64(32),
                               commit: p.u64(40), shown: p.u64(48)))
          }
        default: break
        }
      }
      _ = plain.count
  }

  /// Порча для проверки — решить, выбросить ли этот пакет (вызывается под cond).
  private func spoil(_ seq: UInt32, _ t: UInt64) -> Bool {
    if seq == killSeq { counters.killed += 1; return true }
    if burstLen > 0 && burstEvery > 0 {
      if nextBurst == 0 { nextBurst = t + UInt64(burstEvery * 1e9) }
      if t >= nextBurst { burstLeft = burstLen; nextBurst = t + UInt64(burstEvery * 1e9) }
      if burstLeft > 0 { burstLeft -= 1; counters.dropped += 1; return true }
    }
    if lossPercent > 0 && Double.random(in: 0..<100) < lossPercent { counters.dropped += 1; return true }
    return false
  }

  private func sendPacket(_ f: OutFrame, _ i: Int, retransmit: Bool) {
    let total = f.data.count
    let cnt = max(1, (total + Proto.payload - 1) / Proto.payload)
    let off = i * Proto.payload, len = min(Proto.payload, total - off)
    cond.lock()
    if retransmit { counters.retx += 1 }
    let drop = spoil(f.seq, nowNs())
    cond.unlock()
    if drop { return }
    f.data.withUnsafeBytes { src in
      pkt.withUnsafeMutableBytes { p in
        p.storeBytes(of: Proto.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
        p.storeBytes(of: Proto.T.video.rawValue, toByteOffset: 4, as: UInt8.self)
        p.storeBytes(of: f.flags | (retransmit ? Proto.flagRetx : 0), toByteOffset: 5, as: UInt8.self)
        p.storeBytes(of: session.littleEndian, toByteOffset: 6, as: UInt16.self)
        p.storeBytes(of: f.seq.littleEndian, toByteOffset: 8, as: UInt32.self)
        p.storeBytes(of: UInt16(i).littleEndian, toByteOffset: 12, as: UInt16.self)
        p.storeBytes(of: UInt16(cnt).littleEndian, toByteOffset: 14, as: UInt16.self)
        p.storeBytes(of: UInt32(total).littleEndian, toByteOffset: 16, as: UInt32.self)
        p.storeBytes(of: f.displayNs.littleEndian, toByteOffset: 20, as: UInt64.self)
        if len > 0 { memcpy(p.baseAddress! + Proto.videoHeader, src.baseAddress! + off, len) }
        sealAndSend(UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(p)[0..<(Proto.videoHeader + len)]))
      }
    }
  }

  /// Досылка — вперёд всего; тем же ровным темпом.
  private func drainRetx(_ nsPerPkt: Double) {
    cond.lock(); let r = retx; retx.removeAll(); let frames = r.map { ring[Int($0.seq % 64)] }; cond.unlock()
    guard !r.isEmpty else { return }
    let start = nowNs()
    for (k, (item, f)) in zip(r, frames).enumerated() {
      guard let f, f.seq == item.seq else { continue }
      if k > 0 { waitUntilNs(start + UInt64(Double(k) * nsPerPkt)) }
      sendPacket(f, item.idx, retransmit: true)
    }
  }

  private func sendLoop() {
    while true {
      cond.lock()
      while queue.isEmpty && retx.isEmpty && !closed { cond.wait() }
      if closed { cond.unlock(); return }
      let f: OutFrame? = retx.isEmpty ? queue.removeFirst() : nil
      if let f {
        ring[Int(f.seq % 64)] = f
        if killEvery > 0 {
          let t = nowNs()
          if nextKill == 0 { nextKill = t + UInt64(killEvery * 1e9) }
          if t >= nextKill { killSeq = f.seq; nextKill = t + UInt64(killEvery * 1e9) }
        }
      }
      cond.unlock()
      if stallEvery > 0 && f != nil {
        let t = nowNs()
        if nextStall == 0 { nextStall = t + UInt64(stallEvery * 1e9) }
        if t >= nextStall { nextStall = t + UInt64(stallEvery * 1e9); waitUntilNs(t + UInt64(stallMs * 1e6)) }
      }
      let rate = viaUsb ? 4000 : rateMbps   // провод — без темпа эфира: пакеты копятся в передачи USB
      let nsPerPkt = Double((Proto.videoHeader + Proto.payload + 28) * 8) / (rate * 1e6) * 1e9
      guard let f else { drainRetx(nsPerPkt); continue }
      let cnt = max(1, (f.data.count + Proto.payload - 1) / Proto.payload)
      let start = nowNs()
      for i in 0..<cnt {
        if i > 0 { waitUntilNs(start + UInt64(Double(i) * nsPerPkt)) }   // ровный темп, без пачки
        sendPacket(f, i, retransmit: false)
        if i % 8 == 7 { drainRetx(nsPerPkt) }   // дозапрос — не ждёт конца большого кадра
      }
      f.sent(start, nowNs())
    }
  }
}

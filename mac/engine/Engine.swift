// Сеанс второго монитора — общий для программы в трее и для проверок из терминала (popkad).
// Pi называет свой монитор → виртуальный дисплей ровно с его пикселями и частотой → захват → HEVC → UDP;
// курсор — отдельно. Сеанс останавливается целиком: связь, дисплей, AWDL — как было (docs/STREAM.md).
import AppKit
import CoreVideo
import Foundation

struct EngineOptions {
  var host = ""                  // имя или адрес приёмника — его находит поиск (Discovery), своего по умолчанию нет
  var retina = false
  var bitrateMbps = 100.0
  var maxQP = 22
  var rateMbps = 400.0
  var videoCursor = false        // курсор в кадре (как на этапе 1), иначе — своим слоем Pi
  var lossPercent = 0.0, burstLen = 0, killEvery = 0.0   // нарочная порча — для проверки
  var stallMs = 0.0, stallEvery = 4.0                     // нарочный провал отправки раз в stallEvery с — для проверки
  var quality = false            // мерило чёткости: каждый кадр распаковать на Mac и сравнить с захватом
  var muteMs = 0.0               // нарочно молчать столько мс раз в 10 с — для проверки (плашка «нет связи» на Pi)
  var input = PiInputSettings()  // мышь и клавиатура, подключённые к Pi: управляют ли Mac, скорость, колесо…
  var inputOnly = false          // только мышь и клавиатура Pi: без дисплея и картинки (экран выключен, docs/APP.md)
  var tablet = false             // приёмник — планшет Android (ключи P-256, свой номер дисплея; docs/TABLET.md)
  var tabletPoints = 1280        // ширина стола планшета в точках: 1280 — «как 1280×800» Retina (VirtualScreen.tabletPoints)
  var usb = true                 // провод USB до планшета, когда он воткнут (UsbLink; docs/TABLET.md «Провод USB»)
  var tabletSerial = ""          // серийный номер планшета с прошлого сеанса ("" — узнать у планшета, сообщение Device)
  var audioTest = ""             // проверка звука монитора Pi без устройства: "tone" — тон 440 Гц, "clicks" — щелчок раз в секунду
  var audio = false              // звуковое устройство PopkaDisplay → монитор Pi (docs/AUDIO.md): видно, пока идёт картинка
  var iface = ""                 // проверка: связь только через этот интерфейс («en0» — Wi-Fi при проводе; docs/CABLE.md)
  var rotation = 0               // монитор Pi повёрнут по часовой: 0, 90, 180, 270 (docs/ROTATION.md)
  var tabletAutoRotate = true    // планшет поворачивается по датчику (альбом ↔ портрет — дисплей в новое положение; ROTATION.md)
  var wake = true                // будить дисплей и зеркалить встроенный при закрытой крышке (Waker) — в начале сеанса;
                                 // дальше — Engine.wake
  var lidClosedAt: UInt64 = 0    // когда закрыли крышку (nowNs; 0 — не знаем): первые 2,5 с macOS сама переходит в
                                 // «режим закрытой крышки» — зеркало раньше не ставить (Waker)
}

enum PairStep: Equatable {
  case needed                     // Pi нас не знает — нужно сопряжение
  case waiting                    // просим Pi показать код
  case enterCode                  // код на мониторе Pi — ввести здесь
  case wrongCode                  // не совпал — ещё раз
  case failed(String)
}

enum EngineState: Equatable {
  case connecting                 // ищу Pi / жду ответа
  case pairing(PairStep)          // сопряжение Mac и Pi
  case running(PiMode)            // дисплей есть, кадры идут
  case capturePermissionNeeded    // macOS отклонила захват экрана
  case stopped(String?)           // остановлен (с причиной, если не сам)

  var isStopped: Bool {
    switch self {
    case .stopped, .capturePermissionNeeded: true
    default: false
    }
  }
}

/// Цифры за секунду — для панели.
struct EngineStats {
  var fps = 0, shown = 0, lost = 0
  var mbps = 0.0
  var lagMs: Double?              // картинка позже кабеля
  var cursorLagMs: Double?        // курсор позже кабеля
  var text = ""                   // та же секунда строкой (журнал, терминал)
  var stages: Trace.Stages?       // путь кадра по участкам, медианы за секунду
  var mouseLagMs: Double?         // мышь Pi: событие на Pi → событие macOS (медиана)
  var viaUsb = false              // планшет: сеанс идёт по проводу USB
  var path: String?               // путь к приёмнику: «USB», «Wi‑Fi», «провод» (NetPath; панель — рядом с именем)
}

final class Engine {
  let options: EngineOptions
  let trace = Trace()
  /// Мерило чёткости (options.quality): итог — quality?.finish(dir:).
  private(set) var quality: QualityMeter?
  private(set) var state: EngineState = .stopped(nil)
  private(set) var mode: PiMode?
  var onState: ((EngineState) -> Void)?
  var onSecond: ((EngineStats) -> Void)?
  /// Мышь и клавиатура Pi → Mac.
  let mouse = PiMouse()
  let keyboard = PiKeyboard()
  /// Крышка закрыта — macOS усыпляет наш дисплей: будить; мышь и клавиатура Pi — «пользователь что-то делает».
  let waker = Waker()
  /// Будит ли этот сеанс дисплей и зеркалит ли встроенный экран при закрытой крышке. У сеанса Малинки — всегда; у
  /// планшета — пока картинки на Малинке нет: два сеанса не должны спорить, чьим зеркалом стать встроенному экрану, а
  /// один планшет при закрытой крышке без этого гаснет через 1–2 с. Меняет программа, на главной очереди.
  var wake: Bool {
    didSet {
      guard wake != oldValue, !stopping, let id = screen?.id else { return }
      if wake { waker.start(displayID: id); onNote?("крышка: экран будит и зеркалит этот сеанс") } else { waker.stop() }
    }
  }
  /// Дисплей, созданный заранее (Engine.earlyScreen): приёмник назвал тот же режим — сеанс берёт его, другой — свой.
  /// Ставит программа до start, на главной очереди.
  var early: EarlyScreen?
  final class EarlyScreen {
    let mode: PiMode
    let screen: VirtualScreen
    let keeper: ModeKeeper
    let made = nowNs()
    init(mode: PiMode, screen: VirtualScreen, keeper: ModeKeeper) { self.mode = mode; self.screen = screen; self.keeper = keeper }
  }

  /// Дисплей сразу, до связи с приёмником, — по его прошлому режиму и настройкам сеанса (options). Крышку закрыли:
  /// дисплей, что был до закрытия, macOS делает главным за 0,14 с, а появившийся через 0,5 с — только через 0,6–1,8 с
  /// (замер 25.11); чем раньше он есть, тем раньше картинка. На главной очереди.
  static func earlyScreen(mode m: PiMode, options o: EngineOptions) -> EarlyScreen? {
    let keeper = ModeKeeper()   // режимы других экранов — до нашего дисплея
    guard let s = makeScreen(m, o) else { return nil }
    return EarlyScreen(mode: m, screen: s, keeper: keeper)
  }

  /// Монитор повёрнут: дисплей Mac — как его видит человек (вертикальный — стороны наоборот).
  private static func logical(_ m: PiMode, _ o: EngineOptions) -> PiMode {
    let rot = o.tablet ? 0 : o.rotation
    return rot == 90 || rot == 270
      ? PiMode(width: m.height, height: m.width, refreshHz: m.refreshHz, mmW: m.mmH, mmH: m.mmW, name: m.name) : m
  }

  private static func makeScreen(_ m: PiMode, _ o: EngineOptions) -> VirtualScreen? {
    o.tablet ? VirtualScreen(mode: m, retina: true, points: o.tabletPoints, serial: 2)
             : VirtualScreen(mode: logical(m, o), retina: o.retina)
  }

  /// Монитор Малинки без трансляции — Pi узнаёт сразу и в начале каждой картинки.
  var idle = PiIdle() {
    didSet { if idle != oldValue, case .running = state { link?.sendIdle(idle) } }
  }
  /// Их настройки — сразу, без перезапуска сеанса.
  var input: PiInputSettings {
    didSet { mouse.apply(input); keyboard.apply(input) }
  }
  /// Что подключено к Pi (мышь, клавиатуры) — на главной очереди: в начале сеанса и при перемене.
  var onInputDevices: (([PiInputDevice]) -> Void)?
  /// Мышь или клавиатура Pi в ходу, а права «Универсальный доступ» нет — на главной очереди, один раз за сеанс.
  var onInputNeedsPermission: (() -> Void)?
  private var inputPermissionReported = false
  private var mouseSeconds = 0
  /// Папка программы (там журнал и записи хода курсора).
  static let supportDir: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
    .appendingPathComponent("PopkaDisplay")
  /// Сеанс одной мыши: Mac без присмотра (крышка закрыта или экран заблокирован), а на Малинке нажали кнопку мыши или
  /// клавишу — человек у монитора Малинки: включить экран (там окно входа macOS, пароль — её клавиатурой). На главной
  /// очереди; само нажатие Mac не получает.
  var onWantScreen: (() -> Void)?
  /// Сеанс одной мыши: стол Mac показывает другой экран (планшет) — нажатия у Малинки идут в Mac (на тот экран),
  /// монитор не включать. Ставит программа с главной очереди, читает поток приёма.
  let screenElsewhere = Flag()
  final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
      get { lock.lock(); defer { lock.unlock() }; return v }
      set { lock.lock(); v = newValue; lock.unlock() }
    }
  }
  /// Сеанс одной мыши: на мониторе видео, а крышка закрыта (docs/VIDEO.md, «Клавиши Малинки») — пробел, Esc и стрелки
  /// ← → идут плееру (onVideoKey), щелчок мышью — программе (только в журнал: стол Mac — после Esc); остальные
  /// нажатия Mac не получает, мультимедийные (громкость, пауза) — получает. Ставит программа с главной очереди.
  let videoKeys = Flag()
  enum VideoKey: String { case playPause = "пробел", close = "Esc", back = "←", forward = "→", click = "щелчок" }
  /// Нажатие из videoKeys — на главной очереди.
  var onVideoKey: ((VideoKey) -> Void)?
  /// Коды клавиш Linux → клавиши плеера.
  static let videoKeyCodes: [Int: VideoKey] = [57: .playPause, 1: .close, 105: .back, 106: .forward]
  /// Крышка закрыта или экран заблокирован.
  static func unattended() -> Bool {
    if Waker.lidClosed() { return true }
    let d = CGSessionCopyCurrentDictionary() as? [String: Any]
    return (d?["CGSSessionScreenIsLocked"] as? Bool) ?? false
  }
  /// Касания планшета → мышь Mac (только сеанс планшета).
  let touch = TabletTouch()
  /// Яркость монитора, % (Pi — по DDC/CI); nil — монитор не умеет. На главной очереди.
  var onBrightness: ((Int?) -> Void)?
  /// Видео на экран: что с ним на экране (docs/VIDEO.md). На главной очереди.
  var onMovieState: ((PiLink.MovieState) -> Void)?
  /// F2 и замочек клавиатуры Малинки переключают монитор (docs/PHONE.md, «F1 и F2», «Замочек»): F2 — стол Mac, замочек —
  /// заставка (onMacWant); в домашней сборке ещё F1 — стол телефона (Малинка зовёт его сама). Ставит программа с главной очереди;
  /// Малинка узнаёт сразу и раз в секунду.
  var switchKeys = false {
    didSet { if switchKeys != oldValue, !options.tablet { link?.sendSwitchKeys(switchKeys) } }
  }
  /// На Малинке нажали F2 или замочек (при switchKeys). На главной очереди.
  var onMacWant: ((PiLink.MacWant) -> Void)?
  /// Событие для журнала (Pi перезапустился и т. п.).
  var onNote: ((String) -> Void)?
  /// Серийный номер планшета (сообщил сам) — запомнить: со следующего сеанса провод включается сразу. На главной очереди.
  var onTabletSerial: ((String) -> Void)?
  var displayID: CGDirectDisplayID? { screen?.id }
  var awdlEnabled = true          // выключать AWDL на время сеанса
  private var activity: NSObjectProtocol?   // «идёт работа с малой задержкой» — пока сеанс
  var piAddress: String? { link?.address }

  private var link: PiLink?
  private var usbLink: UsbLink?             // сторож провода USB (сеанс планшета)
  private var audio: AudioRelay?            // звук монитора Pi (docs/AUDIO.md)
  private var awdlHeld = false              // AWDL выключен и ради этого сеанса (AwdlGuard.shared — один на программу)
  private var screen: VirtualScreen?
  private var capture: Capture?
  private var encoder: Encoder?
  private var cursor: CursorTracker?
  private var wall: Wallpaper?               // обои экрана Малинки — для её часов, когда Mac уйдёт
  private var wallTimer: DispatchSourceTimer?
  private var timer: Timer?
  private var ticks = 0
  private var stopping = false
  private let tokenLock = NSLock()
  private var tokens: [UInt32: Int] = [:]   // номер кадра → LTR-жетон кодера

  init(options: EngineOptions) {
    self.options = options
    input = options.input
    wake = options.wake
    mouse.apply(input); keyboard.apply(input)
  }

  private func set(_ s: EngineState) {
    state = s
    if case .running = s, audio != nil, options.audio, options.audioTest.isEmpty, !AudioDevice.shared.present {
      AudioDevice.shared.present = true   // картинка идёт — звуковое устройство монитора появляется в macOS
    }
    onState?(s)
  }

  /// Запуск (главный поток). Pi найден по имени или адресу — дальше всё само.
  func start() throws {
    let l = try PiLink(host: options.host, curve: options.tablet ? .p256 : .x25519, iface: options.iface)
    l.inputOnly = options.inputOnly
    l.rateMbps = options.rateMbps
    l.lossPercent = options.lossPercent
    if options.burstLen > 0 { l.burstLen = options.burstLen; l.burstEvery = 3 }
    l.killEvery = options.killEvery
    if options.stallMs > 0 { l.stallMs = options.stallMs; l.stallEvery = options.stallEvery }
    if options.muteMs > 0 { l.muteMs = options.muteMs; l.muteEvery = 10 }
    link = l
    l.onMode = { [weak self] m in DispatchQueue.main.async { self?.gotMode(m) } }
    l.onNeedPairing = { [weak self] _ in DispatchQueue.main.async { self?.set(.pairing(.needed)) } }
    l.onPairCode = { [weak self] in DispatchQueue.main.async { self?.set(.pairing(.enterCode)) } }
    l.onPairFailed = { [weak self] why in DispatchQueue.main.async { self?.set(.pairing(.failed(why))) } }
    l.onPaired = { [weak self] in
      DispatchQueue.main.async {
        guard let self, let l = self.link else { return }
        l.forcePairing = false
        l.rekey()            // новый сеанс — уже сопряжёнными ключами
        self.set(.connecting)
        l.hello()
      }
    }
    l.onBrightness = { [weak self] p, ok in DispatchQueue.main.async { self?.onBrightness?(ok ? p : nil) } }
    l.onMovieState = { [weak self] st in DispatchQueue.main.async { self?.onMovieState?(st) } }
    l.onMacWant = { [weak self] w in DispatchQueue.main.async { self?.onMacWant?(w) } }
    // Pi перезапустился: картинку — с опорного кадра (его распаковщик начал с нуля), форму курсора Pi попросит сам
    l.onPiRestarted = { [weak self] in
      self?.touch.restart()   // планшет считает касания заново
      DispatchQueue.main.async {
        self?.encoder?.restart()
        let who = self?.options.tablet == true ? "Планшет перезапустился" : "Малинка перезапустилась"
        self?.onNote?("\(who) посреди сеанса — новые ключи, картинка с опорного кадра")
      }
    }
    let mouse = self.mouse, keyboard = self.keyboard, waker = self.waker
    mouse.flags = { keyboard.flags }
    mouse.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
    let needPermission: () -> Void = { [weak self] in
      DispatchQueue.main.async {
        guard let self, !self.inputPermissionReported else { return }
        self.inputPermissionReported = true
        self.onInputNeedsPermission?()
      }
    }
    final class Pressed: @unchecked Sendable {   // только поток приёма PiLink
      var buttons: UInt8 = 0
      var keySeq: UInt32 = 0, haveKeySeq = false   // клавиши Pi приходят по три раза (повтор от потерь) — одну
      func freshKey(_ seq: UInt32) -> Bool {
        if haveKeySeq && Int32(bitPattern: seq &- keySeq) <= 0 { return false }
        keySeq = seq; haveKeySeq = true
        return true
      }
      /// Копия последнего нажатия, ушедшего плееру (тот же номер; по равенству — Малинка после перезапуска считает с 1).
      func copyOfVideoKey(_ seq: UInt32) -> Bool { haveKeySeq && seq == keySeq }
    }
    let pressed = Pressed(), inputOnly = options.inputOnly, elsewhere = screenElsewhere, video = videoKeys
    let wantScreen: () -> Void = { [weak self] in DispatchQueue.main.async { self?.onWantScreen?() } }
    let videoKey: (VideoKey) -> Void = { [weak self] k in DispatchQueue.main.async { self?.onVideoKey?(k) } }
    l.onMouse = { m, macNs in
      guard mouse.enabled else { return }
      if inputOnly {   // нажали кнопку (не движение) у Mac без присмотра — включить экран, само нажатие не нужно
        let down = m.buttons & ~pressed.buttons != 0
        pressed.buttons = m.buttons
        if video.value, !elsewhere.value { if down { videoKey(.click) }; return }   // идёт видео — мышь Mac не нужна
        if down, !elsewhere.value, Engine.unattended() { wantScreen(); return }
      }
      waker.poke()
      if PiMouse.allowed { mouse.handle(m, macNs: macNs) } else { needPermission() }
    }
    l.onKey = { k, macNs in
      guard mouse.enabled else { return }
      if inputOnly, video.value, !elsewhere.value {
        // идёт видео: нажатия — плееру или никуда; мультимедийные (громкость) и отпускания — в Mac (зажатое до видео
        // не залипнет)
        if PiKeyboard.media[k.code] == nil, k.value != 0 {
          if k.value == 1, pressed.freshKey(k.seq), let v = Engine.videoKeyCodes[k.code] { videoKey(v) }
          return
        }
      } else if inputOnly, k.value == 1, pressed.copyOfVideoKey(k.seq) {
        // копия (через 3 и 10 мс) нажатия, ушедшего плееру: Esc уже снял видео — это не «нажали, включаю экран»
        // (было 29.11: Esc, и через 4 мс копия включала стол Mac вместо заставки) и не Esc в Mac
        return
      } else if inputOnly, k.value == 1, !elsewhere.value, Engine.unattended() { wantScreen(); return }
      waker.poke()
      if k.value == 1 && PiKeyboard.modifiers[k.code] == nil { mouse.typed() }   // печатают — macOS прячет курсор
      if PiMouse.allowed { keyboard.handle(k, macNs: macNs) } else { needPermission() }
    }
    l.onInputDevices = { [weak self] list in DispatchQueue.main.async { self?.onInputDevices?(list) } }
    if options.tablet {
      let touch = self.touch
      touch.onNeedPermission = needPermission
      touch.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
      l.onTouch = { m in waker.poke(); touch.handle(m) }
      if options.usb {
        l.onDevice = { [weak self] s in DispatchQueue.main.async { self?.gotSerial(s) } }
        l.onPath = { [weak self] p in DispatchQueue.main.async { self?.onNote?("путь до планшета: \(p)") } }
        if !options.tabletSerial.isEmpty { startUsb(options.tabletSerial) }
      }
    }
    l.start()
    if !options.tablet && !options.inputOnly && (options.audio || !options.audioTest.isEmpty) {
      let a = AudioRelay(link: l)
      if options.audioTest.isEmpty {   // звук — от устройства PopkaDisplay; часы устройства — по запасу на Pi
        let dev = AudioDevice.shared
        if !dev.start() { onNote?("звук: порт 127.0.0.1:\(AudioDevice.port) занят — звуковое устройство не слушаю") }
        dev.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
        dev.onSamples = { [weak a] p, n, due in a?.feed(p, frames: n, due: due) }
        a.onRate = { dev.ppm = $0 }
        dev.latencyFrames = AudioRelay.reportedLatency
      } else {
        a.startTone(hz: 440, clicks: options.audioTest == "clicks")
      }
      audio = a
    }
    // Сеанс — работа с малой задержкой: без этого macOS усыпляет таймеры программы в трее без окон (App Nap) —
    // сверка часов шла реже раза в секунду, и Pi принимал это за пропавшую связь (было: плашка «нет связи» мигала)
    activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                     reason: "PopkaDisplay: второй монитор")
    if awdlEnabled { AwdlGuard.shared.acquire(); awdlHeld = true }
    set(.connecting)
    // «я здесь» — 2 раза в секунду, пока Pi не ответил, потом раз в секунду; цифры — раз в секунду
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    l.hello()
  }

  // MARK: звук — задержка для видеоплееров

  private var lastPath: String?
  private var latencySaid: Double?, latencyAt: UInt64 = 0
  private var videoLags: [Double] = [], audioPaths: [Double] = []
  /// Задержка устройства PopkaDisplay (macOS сообщает её программам; видеоплееры сдвигают картинку под звук): путь
  /// звука до HDMI (сеть — половина круга пингов, запас и буфер ALSA на Pi) минус насколько раньше своего мига кусок
  /// уходит, минус опоздание картинки на тот же монитор — тогда звук и картинка на мониторе Малинки сходятся. Медианы
  /// за 10 с (опоздание картинки — 11 мс на стоящем экране и 24 на движущемся: по секундам задержка прыгала,
  /// 24.11); сообщать — не чаще раза в 10 с и если разошлось больше чем на 10 мс (смена сбивает плееры).
  private func tuneAudioLatency(_ l: PiLink, video: Double?) {
    guard options.audio, options.audioTest.isEmpty, let a = audio else { return }
    if let v = video { videoLags.append(v); if videoLags.count > 10 { videoLags.removeFirst() } }
    if let pi = a.piPathMs, pi > 15, let rtt = l.rttMs() {
      audioPaths.append(rtt / 2 + pi - AudioRelay.aheadMs)
      if audioPaths.count > 10 { audioPaths.removeFirst() }
    }
    let now = nowNs()
    guard audioPaths.count >= 3, videoLags.count >= 3, now - latencyAt > 10_000_000_000 else { return }
    let med = { (x: [Double]) in x.sorted()[x.count / 2] }
    let path = med(audioPaths), v = med(videoLags)
    let ms = max(0, path - v)
    if let s = latencySaid, abs(s - ms) <= 10 { return }
    latencySaid = ms
    latencyAt = now
    AudioDevice.shared.latencyFrames = UInt32(ms * 48)
    onNote?(String(format: "звук: задержка для плееров %.0f мс (путь звука %.0f мс, картинка позже кабеля на %.0f — медианы за 10 с)", ms, path, v))
  }

  // MARK: видео на экран (docs/VIDEO.md)

  /// Видео — на этот экран: адрес и линия времени (в момент macAt — часы Mac, нс — слышен кадр media, мкс; rate —
  /// тысячные). Часы Mac переводятся в часы экрана по пингам; пингов ещё нет — false.
  @discardableResult
  func movieOpen(sid: UInt32, url: String, media: Int64, rate: Int32, macAt: UInt64) -> Bool {
    guard let l = link, let off = l.offset(at: nowNs(), window: 5_000_000_000) else { return false }
    l.sendMovieOpen(sid: sid, url: url, media: media, rate: rate, at: UInt64(max(0, Double(macAt) + off)))
    return true
  }
  @discardableResult
  func movieTime(sid: UInt32, media: Int64, rate: Int32, macAt: UInt64) -> Bool {
    guard let l = link, let off = l.offset(at: nowNs(), window: 5_000_000_000) else { return false }
    l.sendMovieTime(sid: sid, media: media, rate: rate, at: UInt64(max(0, Double(macAt) + off)))
    return true
  }
  func movieStop(sid: UInt32) { link?.sendMovieStop(sid: sid) }

  // MARK: поворот планшета (docs/ROTATION.md)

  private var restarting = false
  /// Номер последнего положения курсора: новый курсор после поворота продолжает счёт — приёмник выбрасывает положения
  /// с номером не новее последнего (старые пакеты), и курсор с номером с нуля пропадал до конца сеанса (24.11).
  private var cursorSeq: UInt32 = 0
  /// Кадров подряд кодер не сжал (поток кодера). Секунда таких — кодер сломан или занят: сеанс заново (tick).
  private let dropsInRow = Counter()
  final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    func reset() { lock.lock(); n = 0; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
  }
  /// Планшет повернули альбом ↔ портрет: тот же дисплей Mac — в новом режиме (номер и окна остаются), захват, кодер,
  /// курсор и обои — заново; связь и сеанс — те же. Пересоздавать дисплей нельзя: захват macOS после быстрой смены
  /// дисплеев снимал чужой — дисплей Малинки (24.11).
  private func restartPipeline(_ m: PiMode) {
    guard !restarting, !stopping else { return }
    restarting = true
    onNote?("планшет повернули: \(m.width)×\(m.height) — дисплей в новом положении")
    if let c = cursor { cursorSeq = c.stop() &+ 16 }   // запас: поток старого мог успеть послать ещё одно
    cursor = nil
    wallTimer?.cancel(); wallTimer = nil; wall = nil
    let cap = capture
    capture = nil
    encoder = nil
    Task { [weak self] in
      await cap?.stop()
      await MainActor.run {
        guard let self, !self.stopping else { return }
        self.mode = m
        let s = self.screen
        let keeper = ModeKeeper()
        if let s, s.reconfigure(mode: m, retina: true, points: self.options.tabletPoints) {
          keeper.keep(ours: s.id) { [weak self] n in self?.onNote?(n) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in   // macOS перестраивает экраны
            guard let self, !self.stopping else { return }
            self.restarting = false
            self.startPipeline(m, reuse: s)
          }
        } else {
          self.restarting = false
          self.fail(L("couldn't rotate the tablet display", "дисплей планшета в новое положение не перевести"))
        }
      }
    }
  }

  /// Настройка «Поворачивать по датчику» сменилась — планшету сразу.
  func setTabletAutoRotate(_ on: Bool) { link?.sendView(rotation: 0, autoRotate: on) }

  // MARK: провод USB (планшет)

  private func gotSerial(_ s: String) {
    guard !s.isEmpty, !stopping else { return }
    onTabletSerial?(s)
    if usbLink?.serial != s { usbLink?.stop(); startUsb(s) }
  }

  private func startUsb(_ serial: String) {
    let u = UsbLink(serial: serial)
    u.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
    u.onPipe = { [weak self] p in DispatchQueue.main.async { if let l = self?.link { l.attachUsb(p) } else { p.close("сеанса нет") } } }
    u.start()
    usbLink = u
  }

  // MARK: сопряжение
  func pair() { set(.pairing(.waiting)); link?.startPairing() }
  /// Код с монитора Pi. false — не совпал.
  @discardableResult func submitCode(_ code: String) -> Bool {
    guard let l = link else { return false }
    if l.submitCode(code) { set(.pairing(.waiting)); return true }
    if case .pairing(.failed) = state {} else { set(.pairing(.wrongCode)) }
    return false
  }
  func cancelPairing() { link?.cancelPairing() }

  private func tick() {
    guard let l = link, !stopping else { return }
    ticks += 1
    if ticks % 2 == 0, let dir = Engine.supportDir, let n = MouseTrace.shared.poll(dir: dir) { onNote?(n) }
    if ticks % 2 == 0, let dir = Engine.supportDir { pollFrameTrace(dir: dir, link: l) }
    if mode == nil || ticks % 2 == 0 {
      if case .pairing = state {} else { l.hello() }   // во время сопряжения сеанс не меняем
    }
    if ticks % 2 == 0, l.secure, !options.tablet { l.sendSwitchKeys(switchKeys) }   // пакет мог потеряться
    guard mode != nil, ticks % 2 == 0 else { return }
    let drops = dropsInRow.value
    if drops >= 60 {   // ~1 с захваченных кадров — и ни одного сжатого
      onNote?("кодер не сжимает кадры (\(drops) подряд) — сеанс заново")
      fail(L("the encoder isn't compressing frames", "кодер не сжимает кадры"))
      return
    }
    var st = EngineStats()
    st.text = trace.live(offset: l.offset(at: nowNs()), link: l.takeCounters())
    let n = trace.lastLiveNumbers
    st.fps = n.shown; st.shown = n.shown; st.lost = n.lost; st.mbps = n.mbps; st.lagMs = n.cableMs; st.stages = n.stages
    if let c = cursor?.live() { st.cursorLagMs = c.cableMs; st.text += "\n   " + c.text }
    let ks = keyboard.live()
    if ks.events > 0 {
      st.text += String(format: "\n   клавиатура Pi: %d событий, от события на Pi до события macOS %@", ks.events,
                        ks.lagMs.map { String(format: "%.1f мс", $0) } ?? "—")
    }
    if nowNs() - l.lastHeardNs > 1_500_000_000 { keyboard.releaseAll(); touch.releaseAll() }   // молчит — ничего не держать зажатым
    let ms = mouse.live()
    if ms.events > 0 {
      st.mouseLagMs = ms.lagMs
      let line = String(format: "мышь Pi: %d пакетов, приход %@ / 95 %% %@, ровный ход +%.0f мс, опоздали к ходу %.1f %%",
                        ms.events, ms.lagMs.map { String(format: "%.1f", $0) } ?? "—", ms.lag95.map { String(format: "%.1f мс", $0) } ?? "—",
                        ms.playMs, ms.starved * 100)
      st.text += "\n   " + line
      mouseSeconds += 1
      if mouseSeconds % 30 == 0 { onNote?(line) }   // в журнал — раз в 30 с работы мыши
    }
    st.viaUsb = l.viaUsb
    if options.tablet { st.path = l.viaUsb ? "USB" : "Wi‑Fi" }   // у планшета — свой провод или его Wi-Fi
    else {
      st.path = NetPath.label(to: l.address)   // Малинка: через что macOS шлёт на её адрес
      if st.path != lastPath, let p = st.path { onNote?("путь до Малинки: \(p)") }
      lastPath = st.path
    }
    if let line = audio?.takeLine() { st.text += "\n   " + line }
    tuneAudioLatency(l, video: n.cableMs)
    if st.viaUsb { st.text += "\n   путь: провод USB" }
    if nowNs() - l.lastHeardNs > 3_000_000_000 { st.text += "\n   Pi молчит больше 3 с" }
    if frameTraceUntil != 0 {
      onNote?("секунда: " + st.text.replacingOccurrences(of: "\n   ", with: " | ") + (AwdlGuard.isUp() ? " | AWDL включён" : ""))
    }
    onSecond?(st)
  }

  /// Запись кадров для разбора рывков (docs/APP.md, «Крышка»): флажок trace-frames в папке программы (в нём —
  /// сколько секунд, по умолчанию 40) — в сеансе с картинкой начать; вместе — запись хода курсора (MouseTrace) и
  /// каждая секунда в журнал; время вышло — путь каждого кадра с начала сеанса в frames-<время>.csv (tools/trace_stats).
  private var frameTraceUntil: UInt64 = 0
  private var frameTracePath = ""
  private func pollFrameTrace(dir: URL, link l: PiLink) {
    if frameTraceUntil == 0 {
      guard !options.inputOnly, capture != nil else { return }
      let flag = dir.appendingPathComponent("trace-frames")
      guard let s = try? String(contentsOf: flag, encoding: .utf8) else { return }
      try? FileManager.default.removeItem(at: flag)
      let secs = UInt64(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 40
      frameTraceUntil = nowNs() + secs * 1_000_000_000
      let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
      frameTracePath = dir.appendingPathComponent("frames-\(f.string(from: Date())).csv").path
      onNote?("запись кадров: \(secs) с → \(frameTracePath)")
      if let n = MouseTrace.shared.start(secs, dir: dir) { onNote?(n) }
      waker.noteActivity = true
      return
    }
    guard nowNs() > frameTraceUntil else { return }
    writeFrameTrace(l)
  }

  /// Запись кадров — в файл (время вышло или сеанс кончается).
  private func writeFrameTrace(_ l: PiLink) {
    frameTraceUntil = 0
    waker.noteActivity = false
    let path = frameTracePath, trace = self.trace, off = l.offsetLookup()
    DispatchQueue.global(qos: .utility).async { [weak self] in
      trace.csv(path, offset: off)
      DispatchQueue.main.async { self?.onNote?("запись кадров готова → \(path)") }
    }
  }

  private func gotMode(_ m: PiMode) {
    guard !stopping else { return }
    if let old = mode {
      // планшет повернули альбом ↔ портрет (поворот по датчику): дисплей, захват и кодер — заново, сеанс тот же
      if options.tablet, old != m, (old.width > old.height) != (m.width > m.height) { restartPipeline(m); return }
      if old != m { NSLog("PopkaDisplay: Pi сменил монитор — нужен перезапуск сеанса") }
      return
    }
    mode = m
    // F1 и F2 — сразу, не через секунду: Pi забыл флажок с прежним сеансом, а F1, нажатая в эту секунду, ушла бы в Mac
    // (у Mac без присмотра — «включить экран»: стол Mac вместо телефона)
    if !options.tablet { link?.sendSwitchKeys(switchKeys) }
    if options.inputOnly { set(.running(m)); return }   // только мышь: ни дисплея, ни картинки
    let e = early
    early = nil
    if let e, e.mode == m {
      onNote?(String(format: "дисплей %d создан заранее (%.0f мс назад) — беру его", e.screen.id, Double(nowNs() - e.made) / 1e6))
      startPipeline(m, reuse: e.screen, keeper: e.keeper)
      return
    }
    if e != nil { onNote?("дисплей, созданный заранее, — под другой режим: создаю новый") }
    startPipeline(m)
  }

  private func startPipeline(_ m: PiMode, reuse: VirtualScreen? = nil, keeper given: ModeKeeper? = nil) {
    guard let l = link else { return }
    // монитор повёрнут: дисплей Mac — как его видит человек (вертикальный — стороны наоборот), кадр поворачивается
    // в положение монитора перед сжатием (FrameRotator); курсор и мышь — в координатах человека, Pi поворачивает сам
    let rot = options.tablet ? 0 : options.rotation
    let lm = Engine.logical(m, options)
    let rotator = FrameRotator(degrees: rot, outWidth: m.width, outHeight: m.height)
    let keeper = given ?? (reuse == nil ? ModeKeeper() : nil)   // режимы других экранов — до нашего дисплея (ModeKeeper)
    let made = reuse ?? Engine.makeScreen(m, options)
    guard let s = made else { fail(L("virtual display not created", "виртуальный дисплей не создан")); return }
    keeper?.keep(ours: s.id) { [weak self] n in self?.onNote?(n) }
    screen = s
    let did = s.id, frameW = m.width, frameH = m.height
    touch.geometry = { ScreenMap.of(did, width: frameW, height: frameH) }
    onNote?("дисплей \(s.id): «\(m.name)», \(m.width)×\(m.height) пикселей, \(String(format: "%.2f", m.refreshHz)) Гц")
    waker.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
    let wakes = wake
    waker.lidClosedHint = options.lidClosedAt
    if wakes { waker.start(displayID: s.id) }
    let enc: Encoder
    do { enc = try Encoder(width: m.width, height: m.height, fps: m.refreshHz, bitrateMbps: options.bitrateMbps, maxQP: options.maxQP,
                           referenceFrames: options.tablet ? 2 : nil) }
    catch { fail(error.localizedDescription); return }
    encoder = enc
    let trace = self.trace
    // связь — слабо: она сама держит кодер (onRecover, onReport), и с сильной ссылкой они держали друг друга после
    // конца сеанса — а с ними захват, мышь, Waker; за день — 35 кодеров, аппаратные кончились, новый сеанс «шёл» без
    // единого кадра (25.11: «кнопка не переключает экран»)
    enc.onOutput = { [weak self, weak l] o in
      guard let self, let l else { return }
      self.dropsInRow.reset()
      let seq = trace.encoded(o)
      if let t = o.ltrToken { self.tokenLock.lock(); self.tokens[seq] = t; self.tokenLock.unlock() }
      let flags = (o.key ? Proto.flagKey : 0) | (o.refresh ? Proto.flagRefresh : 0)
      l.enqueue(OutFrame(seq: seq, flags: flags, displayNs: o.displayNs, data: o.data) { a, b in trace.sent(seq, a, b) })
    }
    enc.onDropped = { [weak self] _ in trace.dropped(); self?.dropsInRow.add() }
    if options.quality {
      let q = QualityMeter()
      quality = q
      enc.onEncoded = { pb, sb, id, bytes, rep in q.add(source: pb, encoded: sb, id: id, bytes: bytes, repeated: rep) }
    }
    // восстановление — от подтверждённого LTR; приёмник начал распаковку заново (планшет: декодер пересоздан) — опорный
    l.onRecover = { _, needKey in trace.recoverAsked(); if needKey { enc.restart() } else { enc.requestRecover() } }
    l.onReport = { [weak self] r in
      trace.report(r)
      // распакован (показан или заменён свежим) — его LTR можно подтвердить кодеру
      guard let self, r.status == .shown || r.status == .replaced else { return }
      self.tokenLock.lock()
      let t = self.tokens.removeValue(forKey: r.frame)
      if self.tokens.count > 512 { self.tokens = self.tokens.filter { $0.key + 256 > r.frame } }
      self.tokenLock.unlock()
      if let t { enc.ack(t) }
    }
    let cap = Capture()
    cap.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
    cap.onPermissionDenied = { [weak self] in DispatchQueue.main.async { self?.capturePermissionDenied() } }
    if let dir = Engine.supportDir, let d = FrameDump.fromFlag(dir: dir) {   // флажок dump-frames — первые кадры в файл
      cap.dump = d
      onNote?("запись первых кадров: \(d.path)")
    }
    waker.onTransition = { strict in cap.guardFlashes(strict: strict) }
    cap.onFrame = { pb, id, disp, arr in
      trace.captured()
      let frame = rotator.flatMap { $0.rotate(pb) } ?? pb
      enc.encode(frame, captureId: id, displayNs: disp, arriveNs: arr)
    }
    capture = cap
    let showCursor = options.videoCursor
    let waker = self.waker
    Task { [weak self] in
      do {
        // крышка закрыта (экран включили щелчком мыши Малинки): встроенный — зеркалом нашего ещё до первого кадра —
        // Малинка растворит обои сразу в окно входа, а не в пустой второй экран
        if wakes { await waker.settleClamshell(ours: s.id) }
        try await cap.start(screen: s, width: lm.width, height: lm.height, showsCursor: showCursor)
        await MainActor.run {
          guard let self, !self.stopping else { return }
          if !showCursor {
            var dl: CVDisplayLink?
            CVDisplayLinkCreateWithCGDisplay(s.id, &dl)
            let p = dl.map { CVDisplayLinkGetNominalOutputVideoRefreshPeriod($0) }
            let periodNs = p.map { Double($0.timeValue) / Double($0.timeScale) * 1e9 } ?? 1e9 / m.refreshHz
            let did = s.id, pw = lm.width, ph = lm.height
            self.mouse.geometry = { ScreenMap.of(did, width: pw, height: ph) }
            let c = CursorTracker(link: l, mouse: self.mouse, displayID: s.id, pixelsW: lm.width, pixelsH: lm.height,
                                  periodTicks: nsToMach(UInt64(periodNs.rounded())), seq: self.cursorSeq)
            c.onNote = { [weak self] n in DispatchQueue.main.async { self?.onNote?(n) } }
            c.start()
            self.cursor = c
          }
          self.set(.running(m))
          l.sendIdle(self.idle)
          l.sendView(rotation: rot, autoRotate: self.options.tablet && self.options.tabletAutoRotate)
          self.startWallpaper(displayID: s.id, mode: lm, rotate: rot)
        }
      } catch {
        await MainActor.run {
          if Capture.isPermissionDenied(error) {
            self?.capturePermissionDenied()
          } else {
            self?.fail(L("capture: \(error.localizedDescription)", "захват: \(error.localizedDescription)"))
          }
        }
      }
    }
  }


  /// Обои — Pi: через 2 с после начала картинки, потом раз в минуту (если сменились: отпечаток); экраны перестраивались
  /// последние 2 с — позже. Перед выключением не снимаются (stop: «пока» — сразу).
  private func startWallpaper(displayID: CGDirectDisplayID, mode m: PiMode, rotate: Int = 0) {
    guard let l = link else { return }
    let w = Wallpaper(displayID: displayID, width: m.width, height: m.height)
    let turned = rotate == 90 || rotate == 270
    w.rotator = FrameRotator(degrees: rotate, outWidth: turned ? m.height : m.width, outHeight: turned ? m.width : m.height)
    wall = w
    l.onWallAck = { [weak w] id, missing in w?.ack(id, missing: missing) }
    let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    t.schedule(deadline: .now() + 2, repeating: 60)
    let cap = capture
    t.setEventHandler { [weak self, weak w, weak l, weak t, weak cap] in
      guard let w, let l else { return }
      // экраны только что перестраивались (крышка, видеоповтор) — снять позже: снимок бывает со строкой меню
      if cap?.calm(2) == false { t?.schedule(deadline: .now() + 2, repeating: 60); return }
      w.push(link: l) { r in if let r { DispatchQueue.main.async { self?.onNote?(r) } } }
    }
    t.resume()
    wallTimer = t
  }

  private func fail(_ why: String) {
    stop { _, _ in }
    set(.stopped(why))
  }

  private func capturePermissionDenied() {
    guard !stopping else { return }
    stop { _, _ in }
    set(.capturePermissionNeeded)
  }

  /// Крышку открыли, экран сейчас погаснет: ни кадра, ни курсора больше — приёмник растворит в обоях последнюю
  /// картинку, а не стол, с которого macOS уводит окна на MacBook. На главной очереди.
  func freeze() {
    if let c = capture { onNote?("крышку открыли: картинка застыла — " + c.freeze()) }
    cursor?.stop()
  }

  /// Яркость монитора Pi, %.
  func setBrightness(_ percent: Int) { link?.sendBrightness(percent) }
  /// Выключить Малинку: она завершит систему (docs/PI.md, «Выключить»).
  func powerOffPi() { link?.sendPowerOff() }

  /// Записать путь каждого кадра с начала сеанса (CSV).
  func writeTraceNow(_ path: String) {
    guard let l = link else { return }
    trace.csv(path, offset: l.offsetLookup())
  }

  /// Остановка: Bye, связь, захват, курсор, дисплей, AWDL. В done — итог сеанса (разбор пути кадров) и сдвиг часов
  /// Pi — для записи пути каждого кадра (trace.csv). bye: false — сеанс «только мышь» уступает полному с той же
  /// Малинкой: она примет новый Hello сама, а «пока» начало бы уход картинки в заставку (видео на мониторе — тоже).
  func stop(sleep: Bool = false, bye: Bool = true, _ done: @escaping (String, @escaping (UInt64) -> Double?) -> Void) {
    guard !stopping else { return }
    stopping = true
    timer?.invalidate()   // иначе «я здесь» после Bye заново открывает сеанс на Pi
    timer = nil
    early = nil
    if frameTraceUntil != 0, let l = link { writeFrameTrace(l) }   // сеанс кончился раньше — что успели
    cursor?.stop()
    keyboard.releaseAll()
    touch.releaseAll()
    waker.stop()
    wallTimer?.cancel()
    wallTimer = nil
    // «Пока» — сразу: Малинка в тот же миг начинает растворять картинку в заставке (кадры, что ещё в пути, она
    // покажет, пока растворяет). Было (29.11): сначала снимок обоев (0,06–0,46 с) и ожидание последних отчётов (0,4 с) —
    // после нажатия «выключить» картинка стояла 0,5–1,0 с, и только потом уходила. Обои Малинка берёт с начала сеанса
    // и раз в минуту (startWallpaper). Дважды — потерялся пакет, и Малинка ждала бы 5 с тишины; третий — ниже, вслед.
    let off = link?.offsetLookup() ?? { _ in nil }
    let summary = link == nil ? "" :
      trace.summary(offset: off, keys: encoder?.keys ?? 0, refreshes: encoder?.refreshes ?? 0) + (cursor?.summary() ?? "")
    if bye { link?.bye(sleep: sleep); link?.bye(sleep: sleep) }
    let l = link
    link = nil
    Task { [self] in
      await capture?.stop()
      await MainActor.run {
        if bye { l?.bye(sleep: sleep) }
        l?.close()
        usbLink?.stop()
        usbLink = nil
        audio?.stop()
        audio = nil
        if options.audio && options.audioTest.isEmpty {
          AudioDevice.shared.present = false   // устройство уходит из macOS — как выдернутый кабель
          AudioDevice.shared.onSamples = nil
          AudioDevice.shared.ppm = 0
        }
        capture = nil
        encoder = nil
        cursor = nil
        wall = nil
        screen = nil      // виртуальный дисплей уходит
        if awdlHeld { AwdlGuard.shared.release(); awdlHeld = false }
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        if !state.isStopped { set(.stopped(nil)) }
        done(summary, off)
      }
    }
  }
}

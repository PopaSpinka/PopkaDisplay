// Состояние программы в трее: найденные Pi, включён ли второй монитор, сеанс (Engine), цифры, настройки.
// Mac засыпает — сеанс закрывается с «Mac спит» на Pi; проснулся — снова, если монитор был включён.
// Планшет (docs/TABLET.md) — свой сеанс рядом: свой поиск, своё «включён», свой Engine; Pi его не ждёт и не мешает.
import AppKit
import Combine
import CoreWLAN
import ServiceManagement
import SwiftUI

enum Quality: String, CaseIterable, Identifiable {
  case eco, balance, max
  var id: String { rawValue }
  var title: String {
    switch self { case .eco: L("Economy", "Экономно"); case .balance: L("Balanced", "Баланс"); case .max: L("Maximum", "Максимум") }
  }
  var mbps: Double { ["eco": 40, "balance": 100, "max": 200][rawValue]! }
}

/// Экраны панели (docs/APP.md, «Экраны»): монитор Малинки, планшет; в домашней сборке — и встроенный экран MacBook
/// (окно телефона).
enum ScreenKind: String {
  case monitor, tablet
  /// Для журнала.
  var word: String { ["monitor": "монитор", "tablet": "планшет", "book": "MacBook"][rawValue]! }
}
/// Что на экране: стол Mac (доп. экран; у MacBook — он сам), фильм из плеера (docs/VIDEO.md), ничего (заставка с
/// часами); в домашней сборке — и стол телефона.
enum ScreenShows: Hashable {
  case mac, video, off
  /// Для журнала.
  var word: String {
    switch self {
    case .mac: "стол Mac"
    case .video: "видео"
    case .off: "заставка"
    }
  }
}

@MainActor
final class AppModel: ObservableObject {
  static let shared = AppModel()

  // сеть
  @Published var found: [Discovery.Pi] = []
  // сеанс
  /// Питание (кнопка в панели, ⌥⌘D) — вся система: включает экраны, что были включены в прошлый раз (строки «Монитор»
  /// и «Планшет» помнятся), выключает оба. Мышь Малинки — своим переключателем: она работает и без экранов.
  @Published var power = false { didSet { save("powerWasOn", power) } }   // помнится: перезапуск программы — как было
  /// Строка «Монитор» — экран на мониторе Малинки (помнится).
  @Published var monitorOn: Bool { didSet { save("monitorOn", monitorOn) } }
  /// Экран Малинки должен идти: питание и строка «Монитор».
  var on: Bool { power && monitorOn }
  @Published var state: EngineState = .stopped(nil) { didSet { tabletEngine?.wake = !piShows } }
  /// Картинка идёт на монитор Малинки.
  private var piShows: Bool { if case .running = state { return true }; return false }
  @Published var stats = EngineStats()
  @Published var brightness: Double?            // яркость монитора Pi, % (DDC/CI); nil — монитор не умеет
  @Published private(set) var inputNeedsPermission = false   // ввод с приёмника требует «Универсальный доступ»
  @Published var mode: PiMode?
  @Published var piName = ""
  @Published var pairWrong = false
  @Published var wifi = AppModel.readWifi()       // связь Mac: полоса, канал, скорость (CoreWLAN)
  @Published private(set) var awdlRule = false   // есть ли право выключать AWDL без пароля
  private var checkingAwdlRule = false
  // настройки (UserDefaults)
  @Published var retina: Bool { didSet { save("retina", retina); restartIfRunning() } }
  /// Как повёрнут монитор Малинки по часовой: 0, 90, 180, 270 (docs/ROTATION.md; в «Дисплеях» macOS поворота у
  /// виртуального дисплея нет). Сменили — картинка перезапускается.
  @Published var rotation: Int { didSet { save("piRotation", rotation); restartIfRunning() } }
  @Published var quality: Quality { didSet { save("quality", quality.rawValue); restartIfRunning() } }
  @Published var cursorLayer: Bool { didSet { save("cursorLayer", cursorLayer); restartIfRunning() } }
  @Published var autoStart: Bool { didSet { save("autoStart", autoStart) } }
  @Published var awdlOff: Bool { didSet { save("awdlOff", awdlOff) } }
  @Published var piInput: Bool {
    didSet { save("piInput", piInput); engine?.input = inputForEngine; inputEngine?.input = inputForEngine; updateInputOnly() }
  }
  /// Мышь и клавиатура Малинки: скорость, колесо, кнопки, клавиатура ПК — сразу, без перезапуска сеанса.
  @Published var input: PiInputSettings {
    didSet {
      if let d = try? JSONEncoder().encode(input) { save("piInputSettings", d) }
      engine?.input = inputForEngine
      inputEngine?.input = inputForEngine
    }
  }
  /// Что подключено к Малинке — пока сеанс.
  @Published var inputDevices: [PiInputDevice] = []
  /// Монитор Малинки без трансляции: приглушить или выключить и через сколько (Настройки → Монитор).
  @Published var idle: PiIdle {
    didSet {
      if let d = try? JSONEncoder().encode(idle) { save("piIdle", d) }
      engine?.idle = idle
      tabletEngine?.idle = idle   // планшет без трансляции — так же, как монитор Малинки
    }
  }
  private var inputForEngine: PiInputSettings { var s = input; s.enabled = piInput; return s }
  /// Крышка MacBook и монитор Малинки: открыли — гаснет, закрыли — включается (Настройки → Монитор).
  @Published var piLid: LidRules { didSet { if let d = try? JSONEncoder().encode(piLid) { save("piLid", d) } } }
  /// Крышка MacBook и планшет — так же (Настройки → Планшет).
  @Published var tabletLid: LidRules { didSet { if let d = try? JSONEncoder().encode(tabletLid) { save("tabletLid", d) } } }
  /// Прошлый режим монитора и планшета (помнится) — по нему дисплей создаётся сразу, как закрыли крышку (earlyScreen).
  private var lastPiMode: PiMode? { didSet { if let d = try? JSONEncoder().encode(lastPiMode) { save("lastPiMode", d) } } }
  private var lastTabletMode: PiMode? { didSet { if let d = try? JSONEncoder().encode(lastTabletMode) { save("lastTabletMode", d) } } }
  /// Дисплей, созданный заранее, — ждёт сеанс (не дольше 4 с).
  private var earlyPi: Engine.EarlyScreen?, earlyTablet: Engine.EarlyScreen?
  @Published var lagInMenuBar: Bool { didSet { save("lagInMenuBar", lagInMenuBar) } }
  @Published var preferredPi: String { didSet { save("preferredPi", preferredPi) } }
  // планшет — второй экран (docs/TABLET.md)
  @Published var tablets: [Discovery.Pi] = []
  /// Строка «Планшет» — второй экран на планшете (помнится).
  @Published var tabletOn: Bool { didSet { save("tabletOn", tabletOn) } }
  /// Экран планшета должен идти: питание и строка «Планшет».
  var tabletWanted: Bool { power && tabletOn }
  @Published var tabletState: EngineState = .stopped(nil) { didSet { inputEngine?.screenElsewhere.value = tabletShows } }
  /// Планшет показывает стол Mac — нажатия мыши Малинки без монитора идут на него, монитор не включать.
  private var tabletShows: Bool { if case .running = tabletState { return true }; return false }
  @Published var tabletStats = EngineStats()
  @Published var tabletMode: PiMode?
  /// Ширина стола планшета в точках (VirtualScreen.tabletPoints): 1280 — «как 1280×800» Retina.
  @Published var tabletPoints: Int { didSet { save("tabletPoints", tabletPoints); restartTabletIfRunning() } }
  /// Планшет поворачивается по датчику (альбом ↔ портрет — дисплей пересоздаётся; выключено — только альбом).
  @Published var tabletAutoRotate: Bool { didSet { save("tabletAutoRotate", tabletAutoRotate); tabletEngine?.setTabletAutoRotate(tabletAutoRotate) } }
  /// Окно сопряжения — для планшета (иначе — для Малинки).
  @Published var pairingTablet = false
  @Published var tabletBrightness: Double?      // яркость экрана планшета, %; nil — сеанса нет
  /// «Звук на монитор» (docs/AUDIO.md): выход звука macOS — устройство PopkaDisplay (оно есть, пока идёт картинка на
  /// монитор Малинки). Помнится: монитор появился снова — звук снова на него.
  @Published var soundToMonitor: Bool { didSet { save("soundToMonitor", soundToMonitor) } }
  /// Устройство PopkaDisplay сейчас есть в macOS (картинка на монитор Малинки идёт, драйвер стоит).
  @Published var soundDevicePresent = false
  /// Язык надписей (Настройки → Основные): сменили — панель и окна перерисовываются.
  @Published var language: Lang { didSet { save(Lang.key, language.rawValue) } }
  // видео на экранах (docs/VIDEO.md) — для круга ▶ в строках экранов
  /// Экраны, где идёт видео (открыто или открывается): monitor, tablet.
  @Published var videoOn: Set<String> = []
  /// Экраны, куда фильм позван из панели и ещё не пришёл.
  @Published var videoWanted: Set<String> = []
  /// В плеере PopkaTV открыт фильм — его можно позвать на экран.
  @Published var filmInPlayer = false
  /// Что играет в плеере — строка плеера в панели (docs/APP.md, «Плеер в панели»).
  @Published var nowPlaying: NowPlaying?

  private let defaults = UserDefaults.standard
  private let discovery = Discovery()
  private let tabletDiscovery = Discovery(type: "_popkatablet._udp")
  private var engine: Engine?
  private var tabletEngine: Engine?
  private var resumeAfterWake = false
  private var windows: [String: NSWindow] = [:]

  init() {
    let d = UserDefaults.standard
    d.register(defaults: ["autoStart": true, "awdlOff": true, "cursorLayer": true, "quality": "balance", "piInput": true,
                          "monitorOn": true, "tabletOn": true, "tabletPoints": 1280, "tabletAutoRotate": true])
    retina = d.bool(forKey: "retina")
    language = Lang.current
    rotation = [0, 90, 180, 270].contains(d.integer(forKey: "piRotation")) ? d.integer(forKey: "piRotation") : 0
    quality = Quality(rawValue: d.string(forKey: "quality") ?? "") ?? .balance
    cursorLayer = d.bool(forKey: "cursorLayer")
    autoStart = d.bool(forKey: "autoStart")
    awdlOff = d.bool(forKey: "awdlOff")
    piInput = d.bool(forKey: "piInput")
    if let data = d.data(forKey: "piInputSettings"), let s = try? JSONDecoder().decode(PiInputSettings.self, from: data) {
      input = s
    } else {
      var s = PiInputSettings()
      s.natural = PiInputSettings.systemNatural   // колесо — как было: по настройке Mac
      input = s
    }
    idle = d.data(forKey: "piIdle").flatMap { try? JSONDecoder().decode(PiIdle.self, from: $0) } ?? PiIdle()
    // монитор: закрыли крышку — стол Mac на нём (просьба пользователя 29.11: «как сейчас — по умолчанию»)
    piLid = d.data(forKey: "piLid").flatMap { try? JSONDecoder().decode(LidRules.self, from: $0) } ?? LidRules(closeOn: true)
    tabletLid = d.data(forKey: "tabletLid").flatMap { try? JSONDecoder().decode(LidRules.self, from: $0) } ?? LidRules()
    lastPiMode = d.data(forKey: "lastPiMode").flatMap { try? JSONDecoder().decode(PiMode.self, from: $0) }
    lastTabletMode = d.data(forKey: "lastTabletMode").flatMap { try? JSONDecoder().decode(PiMode.self, from: $0) }
    lagInMenuBar = d.bool(forKey: "lagInMenuBar")
    preferredPi = d.string(forKey: "preferredPi") ?? ""
    monitorOn = d.bool(forKey: "monitorOn")
    soundToMonitor = d.bool(forKey: "soundToMonitor")
    tabletOn = d.bool(forKey: "tabletOn")
    tabletAutoRotate = d.bool(forKey: "tabletAutoRotate")
    tabletPoints = VirtualScreen.tabletPoints.contains(d.integer(forKey: "tabletPoints")) ? d.integer(forKey: "tabletPoints") : 1280
  }
  private func save(_ k: String, _ v: Any) { defaults.set(v, forKey: k) }

  // MARK: запуск

  // MARK: звук на монитор Малинки (выход macOS — PopkaDisplay)

  private var applyingSound = false

  /// Переключатель «Звук на монитор».
  func setSoundToMonitor(_ v: Bool) {
    soundToMonitor = v
    applySound()
  }

  /// Привести выход macOS к выбору: включено и устройство есть — PopkaDisplay (прежний выход — запомнить); выключено,
  /// а выход — PopkaDisplay — вернуть прежний.
  private func applySound() {
    let popka = SystemAudio.device(uid: SystemAudio.popkaUID)
    soundDevicePresent = popka != nil
    guard let popka else { return }
    let cur = SystemAudio.defaultOutput
    applyingSound = true
    defer { DispatchQueue.main.async { self.applyingSound = false } }
    if soundToMonitor, cur != popka {
      if let u = SystemAudio.uid(of: cur) { defaults.set(u, forKey: "soundPrevious") }
      if SystemAudio.setDefaultOutput(popka) { AppLog.write("звук: выход macOS — монитор Малинки (PopkaDisplay)") }
    } else if !soundToMonitor, cur == popka {
      let prev = defaults.string(forKey: "soundPrevious").flatMap { SystemAudio.device(uid: $0) }
      if let p = prev, SystemAudio.setDefaultOutput(p) { AppLog.write("звук: выход macOS — снова прежний") }
    }
  }

  /// Выход или список устройств сменились: выбрали выход в меню «Звук» — переключатель следует выбору; появился
  /// монитор — звук на него, если включено.
  private func soundChanged() {
    let popka = SystemAudio.device(uid: SystemAudio.popkaUID)
    let appeared = popka != nil && !soundDevicePresent
    soundDevicePresent = popka != nil
    if appeared { applySound(); return }
    guard let popka, !applyingSound else { return }
    let isOut = SystemAudio.defaultOutput == popka
    if isOut != soundToMonitor {
      soundToMonitor = isOut
      AppLog.write(isOut ? "звук: в меню «Звук» выбран монитор Малинки" : "звук: в меню «Звук» выбран другой выход")
    }
  }

  func checkAwdlRule() {
    guard !checkingAwdlRule else { return }
    checkingAwdlRule = true
    Task {
      let allowed = await Task.detached(priority: .utility) { AwdlGuard.allowed() }.value
      checkingAwdlRule = false
      if awdlRule != allowed { awdlRule = allowed }
    }
  }

  func boot() {
    AppLog.write("запуск \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?"), автозапуск \(autoStart), Retina \(retina), качество \(quality.rawValue)")
    discovery.onChange = { [weak self] list in
      guard let self else { return }
      AppLog.write("в сети: " + (list.isEmpty ? "никого" : list.map { "\($0.name) (\($0.id.prefix(8))…\($0.paired ? ", сопряжена" : ""))" }.joined(separator: ", ")))
      self.found = list
      if !self.on { self.updateInputOnly() }   // нашлась Малинка — мышь заработает и без экрана
      if self.on, self.engine == nil { self.connect() }
    }
    AwdlGuard.log = { AppLog.write($0) }
    checkAwdlRule()
    AwdlGuard.restoreIfLeftDown()   // прошлый запуск убили посреди сеанса — вернуть AWDL
    discovery.onLog = { AppLog.write($0) }
    discovery.start()
    tabletDiscovery.onChange = { [weak self] list in
      guard let self else { return }
      AppLog.write("планшеты в сети: " + (list.isEmpty ? "никого" : list.map { "\($0.name) (\($0.id.prefix(8))…\($0.paired ? ", сопряжён" : ""))" }.joined(separator: ", ")))
      self.tablets = list
      if self.tabletWanted, self.tabletEngine == nil { self.connectTablet() }
      self.askTabletBattery()
    }
    tabletDiscovery.onLog = { AppLog.write($0) }
    tabletDiscovery.start()
    let bt = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.askTabletBattery() } }
    RunLoop.main.add(bt, forMode: .common)
    SystemAudio.watch { [weak self] in MainActor.assumeIsolated { self?.soundChanged() } }
    soundDevicePresent = SystemAudio.device(uid: SystemAudio.popkaUID) != nil
    let ws = NSWorkspace.shared.notificationCenter
    ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.macSleeps() }
    }
    ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.macWakes() }
    }
    HotKey.shared.register { [weak self] in MainActor.assumeIsolated { self?.toggle() } }
    lid.onChange = { [weak self] closed in self?.lidChanged(closed: closed) }
    lid.start()
    // проверка без крышки: tools/lid open|close — то, что программа делает, когда крышку открыли или закрыли (macOS
    // экраны при этом не перестраивает)
    DistributedNotificationCenter.default().addObserver(forName: .init("com.popka.popkadisplay.lid"), object: nil, queue: .main) { [weak self] n in
      let what = n.object as? String ?? ""
      MainActor.assumeIsolated {
        guard what == "open" || what == "close" else { return }
        AppLog.write("проверка без крышки: «\(what == "open" ? "открыли" : "закрыли")»")
        self?.lidChanged(closed: what == "close")
      }
    }
    // проверка без панели: tools/screen monitor|tablet|book mac|phone|video|off, phone on|off|tablet|book, power,
    // brightness N [tablet], film playpause|previous|next|seek С
    // — как кнопки и ползунок в панели (вы сами)
    DistributedNotificationCenter.default().addObserver(forName: .init("com.popka.popkadisplay.screen"), object: nil, queue: .main) { [weak self] n in
      let what = (n.object as? String ?? "").split(separator: " ").map(String.init)
      MainActor.assumeIsolated {
        guard let self, let w = what.first else { return }
        AppLog.write("проверка без панели: \(what.joined(separator: " "))")
        let arg = what.count > 1 ? what[1] : ""
        switch w {
        case "monitor", "tablet", "book":
          let c: [String: ScreenShows] = ["on": .mac, "mac": .mac, "video": .video, "off": .off]
          if let s = ScreenKind(rawValue: w), let c = c[arg] { self.setScreen(s, c) } else { AppLog.write("проверка без панели: \(w) — mac, phone, video или off") }
        case "power": self.toggle()
        case "film": self.filmControl(arg, position: what.count > 2 ? Double(what[2]) : nil)
        case "brightness":
          guard what.count > 1, let b = Double(what[1]) else { break }
          if what.count > 2, what[2] == "tablet" { self.setTabletBrightness(b) } else { self.setBrightness(b) }
        default: AppLog.write("проверка без панели: не знаю «\(w)»")
        }
      }
    }
    videoHub.screens = { [weak self] in self?.videoScreens() ?? [] }
    videoHub.onLog = { AppLog.write($0) }
    videoHub.onBusy = { [weak self] _ in self?.updateVideoKeys() }
    videoHub.onChange = { [weak self] in
      guard let self else { return }
      if self.videoOn != self.videoHub.busy { self.videoOn = self.videoHub.busy }
      if self.videoWanted != self.videoHub.wanted { self.videoWanted = self.videoHub.wanted }
      if self.filmInPlayer != self.videoHub.hasFilm { self.filmInPlayer = self.videoHub.hasFilm }
      if self.nowPlaying != self.videoHub.nowPlaying { self.nowPlaying = self.videoHub.nowPlaying }
    }
    videoHub.start()
    // окна — после запуска: показ прямо в applicationDidFinishLaunching, пока SwiftUI собирает сцену, валит
    // AttributeGraph (было: падение на первом запуске)
    if !defaults.bool(forKey: "welcomed") { DispatchQueue.main.async { self.showWelcome() } }
    // «Включать при запуске» — когда Mac только загрузился (вход в систему); программу перезапустили (обновили, вышли и
    // открыли) — как было: система была выключена — не включать (просьба пользователя 25.11: «сделай, чтобы он
    // автоматом, когда ты его перезапускаешь, не включался»)
    let boot = ProcessInfo.processInfo.systemUptime < 600
    let wasOn = defaults.object(forKey: "powerWasOn") as? Bool ?? true
    if autoStart && (boot || wasOn) { powerOn() }
    else if autoStart { AppLog.write("запуск: система была выключена — не включаю (Mac работает \(Int(ProcessInfo.processInfo.systemUptime / 60)) мин)") }
  }

  /// Какой Pi: выбранный раньше, иначе первый сопряжённый, иначе первый найденный.
  var chosenPi: Discovery.Pi? {
    found.first { $0.id == preferredPi } ?? found.first { $0.paired } ?? found.first
  }

  // MARK: питание и строки экранов

  /// Кнопка питания и ⌥⌘D (вы сами) — вся система: что-то показывается (стол Mac или телефона, видео) — всё на
  /// заставку (видео — обратно в плеер); ничего — как было: экраны Mac и стол телефона там, где был.
  func toggle() {
    if anythingOn { allOff() } else { allOn() }
  }
  /// Показывается что-то хоть на одном экране: стол Mac, стол телефона (и окном на MacBook), видео.
  var anythingOn: Bool {
    return power || !videoOn.isEmpty || !videoWanted.isEmpty
  }

  private func allOff() {
    for id in videoOn.union(videoWanted) { AppLog.write("выключить: видео с экрана «\(id)» — в плеер"); videoHub.giveBack(id) }
    if power { powerOff() }
  }

  private func allOn() { powerOn() }

  // MARK: экраны и что на них (панель, docs/APP.md «Экраны»)

  /// Что на экране сейчас — или что вы только что попросили. Стол телефона уезжает на другой экран — прежний его уже не
  /// показывает (что там будет, видно, когда переезд закончится).
  func shows(_ s: ScreenKind) -> ScreenShows {
    switch s {
    case .monitor: return on ? .mac : videoHere(s) ? .video : .off
    case .tablet: return tabletWanted ? .mac : videoHere(s) ? .video : .off
    }
  }
  /// Видео на экране — идёт или позвано из панели.
  private func videoHere(_ s: ScreenKind) -> Bool { videoOn.contains(s.rawValue) || videoWanted.contains(s.rawValue) }
  /// Круг ▶ у экрана: в плеере фильм, и экран может его взять (монитор — через сеанс одной мыши, ему нужна мышь
  /// Малинки или телефон), — или видео там уже идёт.
  func videoCircle(_ s: ScreenKind) -> Bool {
    if videoHere(s) { return true }
    guard filmInPlayer else { return false }
    switch s {
    case .monitor: return chosenPi?.paired == true && inputSessionWanted
    case .tablet: return chosenTablet?.paired == true
    }
  }
  /// Название фильма на экране (подпись строки): от показа, иначе — что играет в плеере.
  func videoTitle(_ s: ScreenKind) -> String? {
    guard let t = videoHub.title(s.rawValue) else { return nil }
    return t.isEmpty ? nowPlaying?.title : t
  }
  /// Строка плеера в панели: ⏯, ⏮ ⏭ (серии), место на полосе.
  func filmControl(_ what: String, position: Double? = nil) { videoHub.filmControl(what, position: position) }

  /// Круг в строке экрана (вы сами): Mac, ▶; `.off` — нажали выбранный Mac.
  func setScreen(_ s: ScreenKind, _ c: ScreenShows) {
    let now = shows(s)
    AppLog.write("панель: \(s.word) — \(c.word)" + (now == c ? " (и так — обратно в плеер)" : ""))
    // круг ▶: видео на экране — нажали снова или выбрали другое — оно уходит в плеер, экран — к выбранному; видео нет —
    // стол Mac уходит, фильм из плеера зовётся сюда
    if now == .video { videoHub.giveBack(s.rawValue); if c == .video { return } }
    switch (s, c) {
    case (_, .video):
      if now == .mac { if s == .monitor { applyMonitor(false) } else { applyTablet(false) } }
      videoHub.want(s.rawValue)
    case (.monitor, .mac): setMonitor(true)
    case (.monitor, .off): if on { applyMonitor(false) }
    case (.tablet, .mac): setTablet(true)
    case (.tablet, .off): if tabletWanted { applyTablet(false) }
    }
  }

  /// Включить систему — экраны, что были включены (ни одного — оба).
  func powerOn() {
    if !monitorOn && !tabletOn { monitorOn = true; tabletOn = true }
    power = true
    AppLog.write("включить: " + [monitorOn ? "монитор" : nil, tabletOn ? "планшет" : nil].compactMap { $0 }.joined(separator: " и "))
    if monitorOn { startMonitor() }
    if tabletOn { connectTablet() }
  }

  /// Выключить систему: оба экрана; строки помнят, что было включено.
  func powerOff() {
    power = false
    stopMonitor(why: "выключить")
    stopTablet(why: "выключить планшет")
  }

  /// Строка «Монитор» (вы сами).
  func setMonitor(_ v: Bool) {
    applyMonitor(v)
  }

  /// Строка «Планшет» (вы сами) — так же.
  func setTablet(_ v: Bool) {
    applyTablet(v)
  }

  /// Монитор включить или выключить. Система выключена — включить её с одним монитором; выключили последний экран —
  /// выключить систему (строка помнит монитор — питание вернёт его).
  private func applyMonitor(_ v: Bool) {
    if v {
      if !power { tabletOn = false; power = true }
      monitorOn = true
      startMonitor()
    } else if power && tabletOn {
      monitorOn = false
      stopMonitor(why: "монитор выключить")
    } else {
      powerOff()
    }
  }

  /// Планшет — так же, как монитор.
  private func applyTablet(_ v: Bool) {
    if v {
      if !power { monitorOn = false; power = true }
      tabletOn = true
      connectTablet()
    } else if power && monitorOn {
      tabletOn = false
      stopTablet(why: "планшет выключить")
    } else {
      powerOff()
    }
  }

  private func startMonitor() {
    guard on else { return }
    stopInputOnly(handover: true) { [weak self] in self?.connect() }   // сеанс одной мыши — уступает полному
  }

  private func stopMonitor(sleep: Bool = false, why: String, done: (() -> Void)? = nil) {
    AppLog.write(sleep ? "Mac засыпает — сеанс закрыт" : why)
    guard let e = engine else { state = .stopped(nil); done?(); updateInputOnly(); return }
    engine = nil
    e.stop(sleep: sleep) { [weak self] summary, _ in
      self?.stats = EngineStats()
      self?.brightness = nil
      self?.inputDevices = []
      self?.testPattern?.close(); self?.testPattern = nil
      self?.state = .stopped(nil)
      done?()
      self?.updateInputOnly()   // экран выключили — мышь Малинки остаётся (если включена)
    }
  }

  func connect() {
    guard on, engine == nil else { return }
    guard state != .capturePermissionNeeded || CGPreflightScreenCaptureAccess() else { return }
    guard let pi = chosenPi else { state = .connecting; armFallback(); return }   // ищем — подключимся, как найдётся
    state = .connecting
    piName = pi.name
    Discovery.resolve(pi) { [weak self] addr, why in
      MainActor.assumeIsolated {
        guard let self, self.on, self.engine == nil else { return }
        guard let addr else {
          // адрес не узнался (Малинка перезапускалась, сеть моргнула) — ещё раз через 3 с, пока монитор включён
          AppLog.write("адрес \(pi.name) не узнать (\(why)) — ещё раз через 3 с")
          self.state = .connecting
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
          return
        }
        AppLog.write("подключаюсь: \(pi.name) → \(addr) (адрес за \(why))")
        self.startEngine(host: addr)
      }
    }
  }

  /// Поиск молчит 3 с, а Малинка уже была — подключиться к её прошлому адресу (после перезагрузки Mac первый поиск
  /// шёл 20 с). Не ответила за 5 с (адрес сменился) — бросить и ждать поиска.
  private var fallbackArmed = false
  private var engineHost = ""
  private func armFallback() {
    guard !fallbackArmed else { return }
    fallbackArmed = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      guard let self else { return }
      self.fallbackArmed = false
      guard self.on, self.engine == nil, self.found.isEmpty,
            let host = self.defaults.string(forKey: "lastPiHost"), let name = self.defaults.string(forKey: "lastPiName") else { return }
      AppLog.write("поиск молчит 3 с — подключаюсь к прошлому адресу: \(name) → \(host)")
      self.piName = name
      self.startEngine(host: host)
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
        guard let self, let e = self.engine, self.engineHost == host, case .connecting = self.state else { return }
        AppLog.write("по прошлому адресу не ответила за 5 с — жду поиска")
        self.engine = nil
        e.stop(sleep: false) { [weak self] _, _ in
          guard let self else { return }
          self.state = .connecting
          if self.on, !self.found.isEmpty { self.connect() }
        }
      }
    }
  }

  private func startEngine(host: String) {
    engineHost = host
    var o = EngineOptions()
    o.host = host
    o.retina = retina
    o.bitrateMbps = quality.mbps
    o.videoCursor = !cursorLayer
    o.input = inputForEngine
    o.audio = true   // звуковое устройство PopkaDisplay — пока идёт картинка (стоит ли драйвер — его дело)
    o.lidClosedAt = lid.closedAt
    o.rotation = rotation
    let e = makeEngineWithInput(o)
    e.early = earlyPi; earlyPi = nil
    e.idle = idle
    e.awdlEnabled = awdlOff
    e.switchKeys = switchKeysOn   // крышка закрыта: F2 Малинки — стол Mac, замочек — заставка (F1 — телефон)
    e.onMacWant = { [weak self] w in self?.macWanted(w) }
    e.onState = { [weak self] st in
      guard let self else { return }
      AppLog.write("состояние: \(st)")
      self.state = st
      if st.isStopped {   // монитора нет — ни проверочной картинки, ни списка устройств Малинки
        self.testPattern?.close(); self.testPattern = nil
        self.inputDevices = []
      }
      switch st {
      case .running(let m):
        self.mode = m; self.closeWindow("pair"); self.piPowerOffAt = nil
        if self.lastPiMode != m { self.lastPiMode = m }
        self.defaults.set(self.engineHost, forKey: "lastPiHost")   // на случай, если поиск будет молчать
        self.defaults.set(self.piName, forKey: "lastPiName")
      case .pairing(.needed): break
      case .pairing(.enterCode): self.pairWrong = false; self.showPair()
      case .pairing(.wrongCode): self.pairWrong = true; self.showPair()
      case .pairing(.failed): self.showPair()
      case .stopped(_?), .capturePermissionNeeded:
        self.engine = nil; self.stats = EngineStats(); self.brightness = nil
        // сбой — заново; запись экрана запрещена — ждать кнопки «Разрешить запись экрана…»
        if self.on, st != .capturePermissionNeeded {
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
        }
      default: break
      }
    }
    e.onSecond = { [weak self] st in
      self?.stats = st; self?.wifi = AppModel.readWifi()
    }
    e.onNote = { AppLog.write($0) }
    e.onInputDevices = { [weak self] list in
      if self?.inputDevices != list {
        AppLog.write("у Малинки: " + (list.isEmpty ? "ничего" : list.map(\.name).joined(separator: ", ")))
      }
      self?.inputDevices = list
    }
    e.onBrightness = { [weak self] p in
      guard let self, !self.piPacer.moving else { return }   // ползунок двигают — эхо Pi не мешает
      self.brightness = p.map(Double.init)
    }
    engine = e
    do {
      try e.start()
    } catch {
      engine = nil
      state = .stopped(error.localizedDescription)
      AppLog.write("не запустить сеанс: \(error.localizedDescription)")
    }
  }

  private func restartIfRunning() {
    guard engine != nil else { return }
    stopMonitor(why: "настройки поменялись — перезапуск") { [weak self] in self?.startMonitor() }
  }

  var sessionActive: Bool { engine != nil }

  // MARK: управление Mac с приёмника

  private var inputPermissionAsked = false

  private func makeEngineWithInput(_ options: EngineOptions) -> Engine {
    let engine = Engine(options: options)
    engine.onInputNeedsPermission = { [weak self] in self?.askInputPermission() }
    return engine
  }

  private func askInputPermission() {
    guard !PiMouse.allowed, !inputNeedsPermission else { return }
    inputNeedsPermission = true
    AppLog.write("управление Mac с приёмника: нужно разрешение «Универсальный доступ»")
    if !inputPermissionAsked {
      inputPermissionAsked = true
      PiMouse.askPermission()
    }
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
      MainActor.assumeIsolated {
        guard let self else { t.invalidate(); return }
        guard PiMouse.allowed else { return }
        self.inputNeedsPermission = false
        AppLog.write("управление Mac с приёмника: разрешение «Универсальный доступ» выдано")
        t.invalidate()
      }
    }
  }
  func openAccessibilitySettings() {
    PiMouse.askPermission()
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }

  // MARK: яркость — монитора Малинки (DDC/CI) и экрана планшета

  private let piPacer = BrightnessPacer(), tabletPacer = BrightnessPacer()
  /// Ползунок — сеансу, что сейчас с экраном: столу Mac или, когда на экране видео, сеансу одной мыши (монитор) и тихому
  /// сеансу видео (планшет).
  func setBrightness(_ v: Double) {
    brightness = v
    piPacer.push { [weak self] in if let self, let b = self.brightness { (self.engine ?? self.inputEngine)?.setBrightness(Int(b.rounded())) } }
  }
  func setTabletBrightness(_ v: Double) {
    tabletBrightness = v
    tabletPacer.push { [weak self] in
      if let self, let b = self.tabletBrightness { (self.tabletEngine ?? self.tabletVideoEngine)?.setBrightness(Int(b.rounded())) }
    }
  }

  // MARK: выключить Малинку — чтобы её можно было выдернуть из розетки (docs/PI.md, «Выключить»)

  /// Когда попросили выключить Малинку: настройки пишут «выключается»; снова на связи — забывается.
  @Published var piPowerOffAt: Date?
  /// С Малинкой есть сеанс — полный или одной мыши: команда дойдёт.
  var piReachable: Bool { (engine ?? inputEngine) != nil }

  func powerOffPi() {
    guard let e = engine ?? inputEngine else { return }
    AppLog.write("выключить Малинку: прошу её завершить систему")
    e.powerOffPi()
    piPowerOffAt = Date()
    // монитор — выключить: Малинки сейчас не будет (через 0,3 с — пусть повторы команды успеют уйти)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self, self.on else { return }
      self.setMonitor(false)
    }
  }

  // MARK: сопряжение

  func pair() { pairingTablet = false; engine?.pair() }
  func submitCode(_ code: String) { if pairingTablet { tabletEngine?.submitCode(code) } else { engine?.submitCode(code) } }
  func cancelPairing() {
    if pairingTablet { tabletEngine?.cancelPairing(); closeWindow("pair"); setTablet(false); return }
    engine?.cancelPairing(); closeWindow("pair"); setMonitor(false)
  }
  /// Сопряжение, что сейчас в окне: планшета или Малинки.
  var pairingState: EngineState { pairingTablet ? tabletState : state }
  var pairingName: String { pairingTablet ? (chosenTablet?.name ?? L("Tablet", "планшетом")) : (chosenPi?.name ?? L("Raspberry Pi", "Малинкой")) }
  func forget(_ key: String) { PairedStore.shared.remove(key); objectWillChange.send() }

  // MARK: мышь Малинки без экрана

  /// Экран Малинки выключен, а её мышь и клавиатура управляют Mac (панель → «Мышь Малинки», она же — «Мышь и
  /// клавиатура» в настройках): свой сеанс без дисплея и картинки. Монитор Малинки он не будит — на нём обои и часы,
  /// приглушение или сон, как без Mac. Включили экран — уступает полному сеансу.
  // MARK: видео на экраны (docs/VIDEO.md)

  let videoHub = VideoHub()
  /// Куда страница может отдать видео: монитор Малинки, пока трансляция стола на нём выключена (сеанс «только мышь»),
  /// и планшет, пока выключена трансляция на него (свой тихий сеанс — открывается, когда видео просят, и закрывается
  /// через 30 с после него).
  private func videoScreens() -> [VideoHub.Screen] {
    var r: [VideoHub.Screen] = []
    if !on, let e = inputEngine, case .running = e.state { r.append(VideoHub.Screen(id: "monitor", name: "мониторе", engine: e)) }
    if tabletEngine == nil, !macAsleep, !quitting, chosenTablet?.paired == true {
      var s = VideoHub.Screen(id: "tablet", name: "планшете", engine: tabletVideoEngine)
      s.prepare = { [weak self] in self?.startTabletVideo() }
      s.release = { [weak self] in self?.stopTabletVideo("видео давно нет") }
      r.append(s)
    }
    return r
  }

  private var tabletVideoEngine: Engine?
  private var tabletVideoStarting = false

  /// Тихий сеанс с планшетом — только для видео: экран планшета он не трогает (флаг «только мышь»), провод USB не
  /// берёт (видео планшет качает сам по Wi‑Fi).
  private func startTabletVideo() {
    guard tabletVideoEngine == nil, !tabletVideoStarting, tabletEngine == nil, let t = chosenTablet, t.paired else { return }
    tabletVideoStarting = true
    Discovery.resolve(t) { [weak self] addr, why in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.tabletVideoStarting = false
        guard let addr, self.tabletEngine == nil, self.tabletVideoEngine == nil else {
          if addr == nil { AppLog.write("видео на планшет: адрес не узнать (\(why))") }
          return
        }
        var o = EngineOptions()
        o.host = addr
        o.tablet = true
        o.inputOnly = true
        o.usb = false
        o.wake = false
        o.input.enabled = false
        let e = Engine(options: o)
        e.awdlEnabled = self.awdlOff
        e.onState = { [weak self, weak e] st in
          AppLog.write("видео на планшет: \(st)")
          if case .stopped = st, let self, self.tabletVideoEngine === e {
            self.tabletVideoEngine = nil
            if self.tabletEngine == nil { self.tabletBrightness = nil }
          }
        }
        // яркость планшета — и под видео (планшет сообщает её в каждом сеансе)
        e.onBrightness = { [weak self, weak e] p in
          guard let self, self.tabletVideoEngine === e, self.tabletEngine == nil, !self.tabletPacer.moving else { return }
          if self.tabletBrightness == nil { AppLog.write("видео на планшет: яркость планшета — \(p.map { "\($0) %" } ?? "не узнать")") }
          self.tabletBrightness = p.map(Double.init)
        }
        e.onNote = { AppLog.write("видео на планшет: " + $0) }
        self.tabletVideoEngine = e
        AppLog.write("видео на планшет: сеанс — \(t.name) → \(addr)")
        do { try e.start() } catch {
          self.tabletVideoEngine = nil
          AppLog.write("видео на планшет: сеанс не запустить — \(error.localizedDescription)")
        }
      }
    }
  }

  private func stopTabletVideo(_ why: String) {
    guard let e = tabletVideoEngine else { return }
    tabletVideoEngine = nil
    if tabletEngine == nil { tabletBrightness = nil }
    AppLog.write("видео на планшет: сеанс закрыт — \(why)")
    e.stop { _, _ in }
  }

  private var inputEngine: Engine?
  private var inputStarting = false, macAsleep = false, quitting = false
  var inputOnlyActive: Bool { inputEngine != nil }

  /// Сеанс Малинки без экрана нужен: её мышь управляет Mac (или Малинка знает телефон — для его строки).
  private var inputSessionWanted: Bool {
    return piInput
  }

  func updateInputOnly() {
    let want = !on && engine == nil && inputSessionWanted && !macAsleep && !quitting && chosenPi?.paired == true
    if want, inputEngine == nil, !inputStarting { startInputOnly() }
    if !want, inputEngine != nil { stopInputOnly() }
  }

  private func startInputOnly() {
    guard let pi = chosenPi else { return }
    inputStarting = true
    Discovery.resolve(pi) { [weak self] addr, why in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.inputStarting = false
        guard !self.on, self.engine == nil, self.inputEngine == nil, self.inputSessionWanted, !self.macAsleep, !self.quitting else { return }
        guard let addr else {
          AppLog.write("мышь без экрана: адрес \(pi.name) не узнать (\(why)) — ещё раз через 3 с")
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.updateInputOnly() }
          return
        }
        var o = EngineOptions()
        o.host = addr
        o.inputOnly = true
        o.input = self.inputForEngine
        let e = self.makeEngineWithInput(o)
        // AWDL — как в полном сеансе: включённая, она уводит Wi-Fi на свои каналы, и пакеты мыши опаздывают (замер 24.11:
        // пинг до Малинки 95 % — 81 мс, каждый четвёртый дольше 20 мс; выключена — 6,3 мс и ни одного) — мышь рывками
        e.awdlEnabled = self.awdlOff
        e.onState = { [weak self, weak e] st in
          switch st {
          case .running:
            AppLog.write("мышь Малинки работает без экрана (\(pi.name))")
            self?.piPowerOffAt = nil
          case .stopped(let why?):
            AppLog.write("мышь без экрана: \(why) — ещё раз через 3 с")
            if let self, self.inputEngine === e { self.inputEngine = nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.updateInputOnly() }
          default: break
          }
        }
        e.onNote = { AppLog.write($0) }
        // яркость монитора под видео: Малинка сообщает её, когда видео пришло (сеанс одной мыши монитор не будит)
        e.onBrightness = { [weak self, weak e] p in
          guard let self, self.inputEngine === e, self.engine == nil, !self.piPacer.moving else { return }
          if self.brightness == nil { AppLog.write("мышь без экрана: яркость монитора — \(p.map { "\($0) %" } ?? "не узнать")") }
          self.brightness = p.map(Double.init)
        }
        // крышка закрыта или экран заблокирован, а на Малинке щёлкнули или нажали клавишу — включить экран: там окно
        // входа macOS, пароль — клавиатурой Малинки. Планшет показывает стол — не включать: нажатия идут на него
        // (пользователь 24.11: монитор выключен, крышка закрыта, работаю мышью Малинки на планшете — монитор включался)
        e.screenElsewhere.value = self.tabletShows
        // на мониторе видео, крышка закрыта — пробел, Esc, стрелки и щелчок — плееру (docs/VIDEO.md, «Клавиши Малинки»)
        e.videoKeys.value = self.videoKeysOn
        e.onVideoKey = { [weak self] k in self?.videoKey(k) }
        e.onWantScreen = { [weak self] in
          guard let self, !self.on, !self.tabletShows else { return }
          AppLog.write("Mac без присмотра (крышка закрыта или экран заблокирован), на Малинке нажали — включаю экран")
          self.monitorFromPi()
        }
        // крышка закрыта: F2 Малинки — стол Mac, замочек — заставка; F1 — стол телефона (зовёт она сама; docs/PHONE.md,
        // «F1 и F2», «Замочек»)
        e.switchKeys = self.switchKeysOn
        e.onMacWant = { [weak self] w in self?.macWanted(w) }
        self.inputEngine = e
        do {
          try e.start()
        } catch {
          self.inputEngine = nil
          AppLog.write("мышь без экрана: не запустить — \(error.localizedDescription)")
        }
      }
    }
  }

  /// handover — уступает полному сеансу с той же Малинкой: без «пока» (Малинка сменит сеанс по новому Hello, а «пока»
  /// начинало уход того, что на мониторе, в заставку — видео замирало под полупрозрачными обоями, потом — стол сразу).
  private func stopInputOnly(handover: Bool = false, _ done: (() -> Void)? = nil) {
    guard let e = inputEngine else { done?(); return }
    inputEngine = nil
    if engine == nil { brightness = nil }
    AppLog.write("мышь без экрана — сеанс закрыт" + (handover ? " (уступает полному, без «пока»)" : ""))
    e.stop(bye: !handover) { _, _ in done?() }
  }


  // MARK: крышка MacBook (docs/APP.md, «Крышка»)

  private let lid = LidWatch()

  /// Крышка закрыта — по LidWatch и проверке без крышки (tools/lid).
  private var lidIsClosed = Waker.lidClosed()

  private func lidChanged(closed: Bool) {
    lidIsClosed = closed
    updateVideoKeys()
    guard !macAsleep, !quitting else { return }
    closed ? lidClosed() : lidOpened()
  }

  /// Открыли, а картинка шла на экран с правилом «гаснет» — ни кадра больше (на экране — последняя картинка, не стол, с
  /// которого macOS уводит окна на MacBook), и выключить: картинка растворяется в обоях с часами, дальше — ждущий режим.
  private func lidOpened() {
    let mon = piLid.openOff && piShows
    let tab = tabletLid.openOff && tabletShows
    guard mon || tab else { return }
    earlyPi = nil; earlyTablet = nil
    if mon { engine?.freeze() }
    if tab { tabletEngine?.freeze() }
    AppLog.write("крышку открыли — гашу " + [mon ? "монитор" : nil, tab ? "планшет" : nil].compactMap { $0 }.joined(separator: " и "))
    if (mon || !on) && (tab || !tabletWanted) { powerOff(); return }   // гаснет всё — строки помнят оба экрана
    if mon { applyMonitor(false) }
    if tab { applyTablet(false) }
  }

  /// Закрыли, а экран с правилом «включается» выключен и в сети — включить: стол Mac — на нём. На батарее — нет: macOS
  /// через 2 с гасит все экраны. На экране видео — оно идёт дальше (пробел, Esc и стрелки Малинки — плееру).
  private func lidClosed() {
    let monKeep = piLid.closeOn && !on && videoHub.busy.contains("monitor")
    let tabKeep = tabletLid.closeOn && !tabletWanted && videoHub.busy.contains("tablet")
    if monKeep || tabKeep {
      AppLog.write("крышку закрыли — на " + [monKeep ? "мониторе" : nil, tabKeep ? "планшете" : nil].compactMap { $0 }.joined(separator: " и ") +
                   " видео: не трогаю" + (monKeep ? " (у Малинки: пробел — пауза, ← → — 10 с, Esc — закрыть)" : ""))
    }
    let monRule = piLid.closeOn && !on && !monKeep
    let tabRule = tabletLid.closeOn && !tabletWanted && !tabKeep
    let mon = monRule && chosenPi?.paired == true
    let tab = tabRule && chosenTablet?.paired == true
    guard mon || tab else {
      if monRule || tabRule { AppLog.write("крышку закрыли — включить нечего: экран не в сети") }
      return
    }
    guard LidWatch.onAC else { AppLog.write("крышку закрыли на батарее — экраны не включаю: macOS через 2 с гасит все экраны"); return }
    AppLog.write("крышку закрыли — включаю " + [mon ? "монитор" : nil, tab ? "планшет" : nil].compactMap { $0 }.joined(separator: " и "))
    if mon { prepareEarly(tablet: false) }
    if tab { prepareEarly(tablet: true) }
    if mon { applyMonitor(true) }
    if tab { applyTablet(true) }
  }

  /// Дисплей — сразу, по прошлому режиму, до связи с экраном (Engine.earlyScreen): macOS раньше сделает его главным.
  /// Сеанс не взял за 4 с (экран не ответил) — убрать: дисплей без картинки не нужен.
  private func prepareEarly(tablet: Bool) {
    guard let m = tablet ? lastTabletMode : lastPiMode else { return }
    var o = EngineOptions()
    o.tablet = tablet
    o.retina = retina
    o.rotation = rotation
    o.tabletPoints = tabletPoints
    let t0 = Date()
    guard let e = Engine.earlyScreen(mode: m, options: o) else { AppLog.write("крышка: дисплей заранее не создан"); return }
    AppLog.write(String(format: "крышка: дисплей %d заранее (%@, %.0f мс)", e.screen.id, tablet ? "планшет" : "монитор", Date().timeIntervalSince(t0) * 1000))
    if tablet { earlyTablet = e } else { earlyPi = e }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self else { return }
      if self.earlyPi === e { self.earlyPi = nil; AppLog.write("крышка: дисплей заранее не понадобился — убран") }
      if self.earlyTablet === e { self.earlyTablet = nil; AppLog.write("крышка: дисплей планшета заранее не понадобился — убран") }
    }
  }

  // MARK: F1, F2 и замочек Малинки (docs/PHONE.md, «F1 и F2», «Замочек»)

  /// Крышка закрыта, на мониторе не видео: F1 клавиатуры Малинки — стол телефона на монитор, F2 — стол Mac, замочек —
  /// заставка (решения пользователя 30.11: и прямо со стола; остальные клавиши и щелчок у заставки — стол Mac, как были;
  /// крышка открыта — обычные клавиши).
  private var switchKeysOn: Bool { lidIsClosed && !videoKeysOn }
  private var switchKeysSaid = false
  private func updateSwitchKeys() {
    let v = switchKeysOn
    engine?.switchKeys = v
    inputEngine?.switchKeys = v
    guard v != switchKeysSaid else { return }
    switchKeysSaid = v
    AppLog.write(v ? "крышка закрыта: F-клавиши Малинки переключают монитор (F2 — стол Mac), замочек — заставка" : "F1, F2 и замочек Малинки — снова обычные клавиши")
  }

  /// На Малинке нажали F2 — стол Mac на монитор (там стол телефона — он уходит); замочек — запереть Mac (как ⌃⌘Q, решение
  /// пользователя 30.11: программы остаются, вход — паролем с клавиатуры Малинки) и погасить оба экрана — монитор и
  /// планшет (и стол телефона на планшете): там заставки. Строки помнят, что было включено, — щелчок или F2 вернут.
  private func macWanted(_ w: PiLink.MacWant) {
    let name = w == .desk ? "F2" : "замочек"
    guard switchKeysOn else { AppLog.write("\(name) на Малинке, а крышка открыта — ничего"); return }
    switch w {
    case .desk:
      guard !on else { AppLog.write("F2 на Малинке: монитор и так у Mac"); return }
      AppLog.write("F2 на Малинке — стол Mac на монитор")
      monitorFromPi()
    case .lock:
      let off = [on ? "монитор" : nil, tabletWanted ? "планшет" : nil].compactMap { $0 }
      AppLog.write("замочек на Малинке — запираю Mac" + (off.isEmpty ? "" : ", гашу " + off.joined(separator: " и ")))
      if PiMouse.allowed { PiKeyboard.lockScreen() } else { AppLog.write("замочек: нет права «Универсальный доступ» — ⌃⌘Q не послать") }
      if power { powerOff() }   // оба экрана — на заставку (решение пользователя 30.11: «гаси и планшет»)
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        AppLog.write("замочек: Mac " + (((d?["CGSSessionScreenIsLocked"] as? Bool) ?? false) ? "заперт" : "не заперт (через 1,5 с)"))
      }
    }
  }

  /// Стол Mac — на монитор по просьбе с Малинки (нажатие у Mac без присмотра, F2): система выключена — включить её
  /// (и планшет, если был включён); на мониторе стол телефона — он уходит.
  private func monitorFromPi() {
    if power { setMonitor(true); return }
    monitorOn = true
    powerOn()
  }

  // MARK: видео на мониторе и клавиши Малинки (docs/VIDEO.md, «Клавиши Малинки»)

  /// Пробел, Esc, стрелки и щелчок Малинки — плееру: на мониторе видео (стола там нет), крышка закрыта.
  private var videoKeysOn: Bool { lidIsClosed && !on && videoHub.busy.contains("monitor") }
  private func updateVideoKeys() {
    updateSwitchKeys()
    let v = videoKeysOn
    guard let e = inputEngine, e.videoKeys.value != v else { return }
    e.videoKeys.value = v
    AppLog.write(v ? "видео на мониторе, крышка закрыта: пробел — пауза, ← → — 10 с, Esc — закрыть" : "клавиши Малинки — снова Mac")
  }

  private func videoKey(_ k: Engine.VideoKey) {
    guard videoKeysOn else { return }
    switch k {
    case .playPause: videoHub.control("monitor", .playPause)
    case .back: videoHub.control("monitor", .seek(-10))
    case .forward: videoHub.control("monitor", .seek(10))
    case .close: videoHub.control("monitor", .close)   // дальше — заставка; щелчок или клавиша — стол Mac («Вход с Малинки»)
    case .click: AppLog.write("видео на мониторе: щелчок — ничего (стол Mac — после Esc и щелчка)")
    }
  }

  // MARK: сон Mac

  private func macSleeps() {
    macAsleep = true
    stopInputOnly()
    if tabletEngine != nil { tabletResumeAfterWake = true; stopTablet(sleep: true, why: "Mac засыпает — сеанс планшета закрыт") }
    guard engine != nil else { return }
    resumeAfterWake = true
    stopMonitor(sleep: true, why: "Mac засыпает")
  }
  private func macWakes() {
    macAsleep = false
    if tabletResumeAfterWake {
      tabletResumeAfterWake = false
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in if self?.tabletWanted == true { self?.connectTablet() } }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.updateInputOnly() }
    guard resumeAfterWake else { return }
    resumeAfterWake = false
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in if self?.on == true { self?.connect() } }
  }

  // MARK: планшет — второй экран (docs/TABLET.md)

  private var tabletResumeAfterWake = false
  var tabletActive: Bool { tabletEngine != nil }

  /// Сопрягали ли этот Mac с планшетом (ключ P-256 — 65 байт) — тогда строка планшета в панели есть и без него в сети.
  var hasPairedTablet: Bool { PairedStore.shared.list.contains { $0.key.count == 130 } }

  /// Какой планшет: сопряжённый, иначе первый найденный.
  var chosenTablet: Discovery.Pi? { tablets.first { $0.paired } ?? tablets.first }

  // MARK: заряд планшета (docs/TABLET.md, «Заряд»)

  /// Заряд выбранного планшета — в строке «Планшет»; nil — планшета нет в сети или он не ответил дважды подряд.
  @Published var tabletBattery: TabletBattery?
  private var batteryAsking = false, batteryMisses = 0

  /// Спросить заряд: раз в 30 с, когда планшет появился в сети и когда открыли панель (открытый вопрос, без сеанса).
  func askTabletBattery() {
    guard let t = chosenTablet, !macAsleep else { if tabletBattery != nil { tabletBattery = nil }; return }
    guard !batteryAsking else { return }
    batteryAsking = true
    TabletBattery.ask(t) { [weak self] b in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.batteryAsking = false
        if let b {
          self.batteryMisses = 0
          if b != self.tabletBattery {
            if self.tabletBattery?.onPower != b.onPower || self.tabletBattery == nil {
              AppLog.write("планшет: заряд \(b.percent) %" + (b.charging ? ", заряжается" : b.onPower ? ", на проводе" : ""))
            }
            self.tabletBattery = b
          }
        } else {
          self.batteryMisses += 1
          if self.batteryMisses >= 2, self.tabletBattery != nil { self.tabletBattery = nil; AppLog.write("планшет: заряд не узнать — не отвечает") }
        }
      }
    }
  }


  private func stopTablet(sleep: Bool = false, why: String, done: (() -> Void)? = nil) {
    guard let e = tabletEngine else { tabletState = .stopped(nil); done?(); return }
    AppLog.write(why)
    tabletEngine = nil
    e.stop(sleep: sleep) { [weak self] _, _ in
      self?.tabletStats = EngineStats()
      self?.tabletBrightness = nil
      self?.tabletState = .stopped(nil)
      done?()
    }
  }

  private func restartTabletIfRunning() {
    guard tabletEngine != nil else { return }
    stopTablet(why: "настройки планшета поменялись — перезапуск") { [weak self] in self?.connectTablet() }
  }

  func connectTablet() {
    guard tabletWanted, tabletEngine == nil, !macAsleep, !quitting else { return }
    guard tabletState != .capturePermissionNeeded || CGPreflightScreenCaptureAccess() else { return }
    guard let t = chosenTablet else { tabletState = .connecting; return }   // ищем — подключимся, как найдётся
    tabletState = .connecting
    Discovery.resolve(t) { [weak self] addr, why in
      MainActor.assumeIsolated {
        guard let self, self.tabletWanted, self.tabletEngine == nil else { return }
        guard let addr else {
          AppLog.write("адрес планшета \(t.name) не узнать (\(why)) — ещё раз через 3 с")
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connectTablet() }
          return
        }
        AppLog.write("планшет: подключаюсь — \(t.name) → \(addr) (адрес за \(why))")
        self.startTabletEngine(host: addr)
      }
    }
  }

  private func startTabletEngine(host: String) {
    stopTabletVideo("включили трансляцию на планшет")
    var o = EngineOptions()
    o.host = host
    o.tablet = true
    o.tabletPoints = tabletPoints
    o.tabletAutoRotate = tabletAutoRotate
    o.rateMbps = 100             // до планшета — не больше ~110 Мбит/с (docs/RESEARCH.md, «Планшет»)
    o.bitrateMbps = quality.mbps
    o.videoCursor = !cursorLayer
    o.input.enabled = false      // мышь и клавиатура Малинки ходят через её сеанс
    o.wake = !piShows            // крышка и зеркало — забота сеанса Малинки, пока картинка на ней (Engine.wake)
    o.lidClosedAt = lid.closedAt
    o.tabletSerial = defaults.string(forKey: "tabletSerial") ?? ""   // провод USB — сразу, если планшет уже знаком
    let e = makeEngineWithInput(o)
    e.early = earlyTablet; earlyTablet = nil
    e.awdlEnabled = awdlOff
    e.idle = idle
    e.onState = { [weak self] st in
      guard let self else { return }
      AppLog.write("планшет: \(st)")
      self.tabletState = st
      switch st {
      case .running(let m):
        self.tabletMode = m; if self.pairingTablet { self.closeWindow("pair") }
        if self.lastTabletMode != m { self.lastTabletMode = m }
      case .pairing(.needed): break
      case .pairing(.enterCode): self.pairingTablet = true; self.pairWrong = false; self.showPair()
      case .pairing(.wrongCode): self.pairingTablet = true; self.pairWrong = true; self.showPair()
      case .pairing(.failed): if self.pairingTablet { self.showPair() }
      case .stopped(_?), .capturePermissionNeeded:
        self.tabletEngine = nil; self.tabletStats = EngineStats(); self.tabletBrightness = nil
        if self.tabletWanted, st != .capturePermissionNeeded {
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connectTablet() }
        }
      default: break
      }
    }
    e.onSecond = { [weak self] st in self?.tabletStats = st }
    e.onNote = { AppLog.write("планшет: " + $0) }
    e.onTabletSerial = { [weak self] s in
      guard let self, self.defaults.string(forKey: "tabletSerial") != s else { return }
      self.defaults.set(s, forKey: "tabletSerial")
      AppLog.write("планшет: серийный номер \(s) — провод USB только с ним")
    }
    e.onBrightness = { [weak self] p in
      guard let self, !self.tabletPacer.moving else { return }
      self.tabletBrightness = p.map(Double.init)
    }
    tabletEngine = e
    do { try e.start() } catch {
      tabletEngine = nil
      tabletState = .stopped(error.localizedDescription)
      AppLog.write("планшет: не запустить сеанс — \(error.localizedDescription)")
    }
  }

  func pairTablet() { pairingTablet = true; tabletEngine?.pair() }

  func requestScreenCapturePermission() {
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { return }
    if state == .capturePermissionNeeded { connect() }
    if tabletState == .capturePermissionNeeded { connectTablet() }
  }

  // MARK: прочее

  /// «5 ГГц · канал 36 · 864 Мбит/с» — как Mac сейчас подключён к Wi‑Fi.
  static func readWifi() -> String {
    guard let i = CWWiFiClient.shared().interface(), i.powerOn(), let ch = i.wlanChannel() else { return L("off", "выключен") }
    let band: String
    switch ch.channelBand {
    case .band2GHz: band = L("2.4 GHz", "2,4 ГГц")
    case .band5GHz: band = L("5 GHz", "5 ГГц")
    case .band6GHz: band = L("6 GHz", "6 ГГц")
    default: band = L("band ?", "полоса ?")
    }
    return L("\(band) · channel \(ch.channelNumber) · \(Int(i.transmitRate())) Mbit/s",
             "\(band) · канал \(ch.channelNumber) · \(Int(i.transmitRate())) Мбит/с")
  }

  var launchAtLogin: Bool {
    get { SMAppService.mainApp.status == .enabled }
    set {
      if newValue { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
      objectWillChange.send()
    }
  }

  func openDisplaySettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
  }

  /// Выход (кнопка в настройках): сеансы прощаются — AppDelegate.applicationShouldTerminate.
  func quit() { NSApp.terminate(nil) }   // сеансы закрывает AppDelegate.applicationShouldTerminate

  /// Закрыть все сеансы (Малинка, планшет, мышь без экрана) — done, когда закрыты все.
  func closeSessions(_ done: @escaping () -> Void) {
    quitting = true
    let g = DispatchGroup()
    g.enter(); stopInputOnly { g.leave() }
    stopTabletVideo("выход")
    g.enter(); stopTablet(why: "выход") { g.leave() }
    g.enter(); stopMonitor(why: "выход") { g.leave() }
    g.notify(queue: .main, execute: done)
  }

  var testPattern: TestPattern?
  func toggleTestPattern() {
    if let t = testPattern { t.close(); testPattern = nil; objectWillChange.send(); return }
    guard let id = engine?.displayID else { return }
    testPattern = TestPattern(displayID: id, text: false)
    objectWillChange.send()
  }

  func saveTrace() {
    guard let e = engine else { return }
    let p = NSSavePanel()
    p.nameFieldStringValue = "popkadisplay-\(Int(Date().timeIntervalSince1970)).csv"
    if p.runModal() == .OK, let url = p.url { e.writeTraceNow(url.path) }
  }

  // MARK: окна (сопряжение, первый запуск)

  func showPair() { show("pair", title: L("Pairing", "Сопряжение"), view: PairView().environmentObject(self)) }
  func showWelcome() { show("welcome", title: "PopkaDisplay", view: WelcomeView().environmentObject(self)) }
  func closeWindow(_ id: String) { windows[id]?.close(); windows[id] = nil }

  private func show<V: View>(_ id: String, title: String, view: V) {
    NSApp.activate(ignoringOtherApps: true)
    if let w = windows[id] { w.makeKeyAndOrderFront(nil); return }
    let host = NSHostingView(rootView: view)
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    w.title = title
    w.contentView = host
    w.isReleasedWhenClosed = false
    w.center()
    w.makeKeyAndOrderFront(nil)
    windows[id] = w
  }
}

/// Ползунок яркости → приёмник: не чаще раза в 40 мс (Pi ставит DDC/CI ~50 мс на команду), последнее значение — всегда
/// (его читает `send` в миг отправки); пока ползунок двигают и ещё 0,6 с, ответ приёмника его не перебивает.
@MainActor private final class BrightnessPacer {
  private var touched = Date.distantPast, sent = Date.distantPast, pending = false
  var moving: Bool { Date().timeIntervalSince(touched) < 0.6 }
  func push(_ send: @escaping () -> Void) {
    touched = Date()
    guard !pending else { return }
    pending = true
    let wait = max(0, 0.04 - Date().timeIntervalSince(sent))
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.pending = false
        self.sent = Date()
        send()
      }
    }
  }
}

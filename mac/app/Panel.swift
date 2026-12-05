// Выпадающая панель из строки меню — по рисунку пользователя (24 ноября 2026), в стиле macOS 27 (Liquid Glass): по
// строке на экран (вариант 1 «Экраны — что на каждом» с холста, выбор пользователя 30.11): «Монитор»
// (Малинки), «Планшет», «MacBook» — значок, подпись, что на нём, справа круги (Mac, телефон; вариант 3 «Круги» с
// холста): стол Mac или стол телефона (docs/PHONE.md; у MacBook — окном); щелчок по выбранному — экран на заставку
// (был свой круг ⏻ — убран по просьбе пользователя 1.12, все экраны гасит кнопка внизу). Пока в плеере PopkaTV
// фильм — у монитора и планшета ещё круг ▶ (просьба пользователя 1.12): фильм на этом экране — или обратно в плеер.
// Под работающим экраном (стол Mac или видео) — его яркость (вариант 1 с холста, 24.11). Пока в плеере PopkaTV фильм —
// внизу строка плеера (вариант 2 «Строкой экрана» с холста, выбор пользователя 1.12): что играет, ⏮ ⏯ ⏭ (серии),
// полоса времени. Ниже — «Сопрячь…», «Разрешить
// мышь Малинки…» и (с ⌥) «Выйти», только когда нужны. Под чертой внизу — «Выключить все экраны» (вся система) и ⚙
// (вариант 4 с холста, выбор пользователя 1.12; было — сверху точка «Работает», ⏻ и ⚙). Разрешение, цифры и «Мышь и клавиатура Малинки» — в Настройках
// (переключатель мыши был и строкой панели — убран по просьбе пользователя 1.12).
import AppKit
import SwiftUI

struct PanelView: View {
  @EnvironmentObject var m: AppModel
  @Environment(\.openSettings) private var openSettings
  @StateObject private var ui = PanelUI()
  @State private var size = PanelSize()   // не наблюдается здесь: шаги размера пересобирают только Sized, не всю панель

  var body: some View {
    Sized(size: size, content: rowsView)
      .background(TopAnchor(size: size))
      .onAppear { TopAnchor.panel?.alphaValue = 1; ui.optionHeld = NSEvent.modifierFlags.contains(.option); m.askTabletBattery() }
      .onDisappear { size.closed() }   // открыли снова — сразу в свой размер, без перехода от прежнего
  }

  private var rowsView: some View {
    PanelRows(width: 290, size: size) {
      Color.clear.frame(height: 4)
      ScreenRow(symbol: "display", title: L("Monitor", "Монитор"), note: monitorNote, options: options(.monitor),
                current: m.shows(.monitor)) { m.setScreen(.monitor, $0) }
      if monitorBrightness {
        BrightnessRow(value: Binding(get: { m.brightness ?? 0 }, set: { m.setBrightness($0) }), label: L("Monitor brightness", "Яркость монитора"))
      }
      if sound {   // звук на монитор — пока есть устройство PopkaDisplay
        SoundRow(on: Binding(get: { m.soundToMonitor }, set: { m.setSoundToMonitor($0) }))
      }
      if showTablet {
        HDivider()
        ScreenRow(symbol: "ipad.landscape", title: L("Tablet", "Планшет"), note: tabletNote, options: options(.tablet),
                  current: m.shows(.tablet), battery: m.tabletBattery) { m.setScreen(.tablet, $0) }
        if tabletBrightness {
          BrightnessRow(value: Binding(get: { m.tabletBrightness ?? 0 }, set: { m.setTabletBrightness($0) }), label: L("Tablet brightness", "Яркость планшета"))
        }
      }
      if m.filmInPlayer, let np = m.nowPlaying {   // в плеере PopkaTV фильм — строка плеера и полоса времени
        HDivider()
        FilmRow(np: np) { m.filmControl($0) }
        TimelineRow(np: np) { m.filmControl("seek", position: $0) }
      }
      if pairingNeeded {
        WideButton(title: L("Pair with \(piName)…", "Сопрячь с \(piName)…"), prominent: true) { m.pair() }
      }
      if tabletPairingNeeded {
        WideButton(title: L("Pair with Tablet…", "Сопрячь с планшетом…"), prominent: true) { m.pairTablet() }
      }
      if capturePermissionNeeded {
        WideButton(title: L("Allow Screen Recording…", "Разрешить запись экрана…")) { m.requestScreenCapturePermission() }
      }
      if m.mouseNeedsPermission {
        WideButton(title: L("Allow Raspberry Pi Mouse…", "Разрешить мышь Малинки…")) { m.openAccessibilitySettings() }
          .help(L("The Raspberry Pi's mouse and keyboard control this Mac — Accessibility access is needed",
                  "Мышь и клавиатура Малинки управляют этим Mac — нужен «Универсальный доступ»"))
      }
      if ui.optionHeld {
        WideButton(title: L("Quit PopkaDisplay", "Выйти из PopkaDisplay")) { m.quit() }
      }
      HDivider().padding(.top, needsGap ? 10 : 0)
      FooterBar(on: m.anythingOn, power: { m.toggle() }, settings: settings)
    }
    .animation(.easeInOut(duration: PanelSize.duration), value: rows)   // строка появилась или ушла — остальные съезжают
  }

  /// Панель — невидимой разом: окно телефона на MacBook появляется и уходит на весь экран, а панель, где нажали круг,
  /// ещё открыта — она закрывается, когда окно станет главным, и на долю секунды была видна поверх него (пользователь
  /// 1.12: «на долю секунды видно поверх окна нашу панельку… после запуска и пропадает»). Закрывает её по-прежнему
  /// SwiftUI (иначе следующий щелчок по значку ушёл бы на «закрыть»); видимой — когда откроется снова (onAppear), а
  /// осталась открытой через 1,5 с — вернуть сразу.

  private var monitorBrightness: Bool { m.brightness != nil && (m.state.isRunning || m.shows(.monitor) == .video) }
  private var sound: Bool { m.state.isRunning && m.soundDevicePresent }
  private var tabletBrightness: Bool { m.tabletBrightness != nil && (m.tabletState.isRunning || m.shows(.tablet) == .video) }
  /// Какие строки сейчас есть — сменились: строки съезжают плавно.
  private var rows: [Bool] {
    let r = [monitorBrightness, sound, showTablet, tabletBrightness, m.filmInPlayer && m.nowPlaying != nil,
             pairingNeeded, tabletPairingNeeded, capturePermissionNeeded, m.mouseNeedsPermission, ui.optionHeld]
    return r
  }

  private var needsGap: Bool { pairingNeeded || tabletPairingNeeded || capturePermissionNeeded || m.mouseNeedsPermission || ui.optionHeld }
  private var pairingNeeded: Bool { if case .pairing(.needed) = m.state { return true }; return false }
  private var tabletPairingNeeded: Bool { if case .pairing(.needed) = m.tabletState { return true }; return false }
  private var capturePermissionNeeded: Bool { m.state == .capturePermissionNeeded || m.tabletState == .capturePermissionNeeded }
  private var piName: String { m.piName.isEmpty ? (m.chosenPi?.name ?? L("Raspberry Pi", "Малинкой")) : m.piName }

  /// Круги экрана: Mac, телефон (Малинка или Mac знают телефон), ▶ (в плеере фильм или видео уже здесь).
  private func options(_ s: ScreenKind) -> [ScreenShows] {
    var r: [ScreenShows] = [.mac]
    if m.videoCircle(s) { r.append(.video) }
    return r
  }
  /// Видео на экране — название фильма; позвали, а он ещё не пришёл — «вывожу видео…».
  private func videoNote(_ s: ScreenKind) -> String {
    guard m.videoOn.contains(s.rawValue) else { return L("starting video…", "вывожу видео…") }
    let t = m.videoTitle(s) ?? ""
    return t.isEmpty ? L("video", "видео") : t
  }

  /// Строка планшета — когда он есть: в сети, включён или когда-то сопряжён.
  private var showTablet: Bool { m.tabletWanted || !m.tablets.isEmpty || m.tabletActive || m.hasPairedTablet }

  /// Что на мониторе Малинки — одной строкой под «Монитор».
  private var monitorNote: String {
    switch m.shows(.monitor) {
    case .mac:
      if m.found.isEmpty, !m.sessionActive { return L("looking for the Pi…", "ищу Малинку…") }
      return note(m.state, name: m.mode?.name ?? m.chosenPi?.monitor ?? "", stats: m.stats, searching: false)
    case .video: return videoNote(.monitor)
    case .off:
      return m.found.isEmpty ? L("offline", "не в сети") : L("clock · online", "часы · в сети")
    }
  }
  /// Что на планшете — одной строкой под «Планшет».
  private var tabletNote: String {
    switch m.shows(.tablet) {
    case .mac:
      return note(m.tabletState, name: m.tabletMode?.name ?? m.chosenTablet?.monitor ?? "", stats: m.tabletStats,
                  searching: m.tablets.isEmpty)
    case .video: return videoNote(.tablet)
    case .off:
      return m.tablets.isEmpty ? L("offline", "не в сети") : L("clock · online", "часы · в сети")
    }
  }

  private func note(_ st: EngineState, name: String, stats: EngineStats, searching: Bool) -> String {
    switch st {
    case .running:
      if stats.wifiBad && stats.path != "USB" {
        return L("Wi‑Fi dropouts", "провалы Wi‑Fi") + (stats.lagMs.map { String(format: L(" · %.0f ms", " · %.0f мс"), $0) } ?? "")
      }
      let n = name.isEmpty ? L("working", "работает") : name   // что работает — видно по точке и переключателю
      return stats.path.map { "\(n) · \(pathWord($0))" } ?? n   // путь: USB, Wi‑Fi или провод
    case .pairing(.needed): return L("not paired", "не сопряжён")
    case .pairing(.failed): return L("pairing failed", "не сопряглись")
    case .pairing: return L("pairing…", "сопряжение…")
    case .capturePermissionNeeded: return L("screen recording permission required", "нужен доступ к записи экрана")
    case .stopped(let why?): return L("error — retrying: \(why)", "ошибка — пробую снова: \(why)")   // что за ошибка — целиком в подсказке строки
    case .connecting, .stopped(nil): return searching ? L("searching…", "ищу в сети…") : L("connecting…", "подключаюсь…")
    }
  }

  /// Путь к экрану (NetPath, Engine): «провод» — на выбранном языке; USB и Wi‑Fi — как есть.
  private func pathWord(_ p: String) -> String { p == "провод" ? L("Ethernet", "провод") : p }

  private func settings() {
    NSApp.activate(ignoringOtherApps: true)
    openSettings()
  }
}

/// Тонкая черта между рядами.
private struct HDivider: View {
  var body: some View { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1).padding(.horizontal, 13) }
}

/// Окно панели растёт и сжимается вниз, верх — на месте. Окно строки меню SwiftUI меняет размер от нижнего края:
/// появилась строка яркости (включили) — окно сначала уезжало вверх, потом вставало под строку меню (пользователь:
/// «окошко двигается»). Верх запоминается, когда панель открылась, и возвращается при каждой смене размера.
struct TopAnchor: NSViewRepresentable {
  var size: PanelSize? = nil   // панели — каждый размер окна для замера перехода
  func makeNSView(context: Context) -> NSView { let a = Anchor(); a.size = size; return a }
  func updateNSView(_ v: NSView, context: Context) { (v as? Anchor)?.size = size }

  /// Окно панели (у его TopAnchor есть PanelSize) — спрятать его разом (PanelView.vanish).
  @MainActor static weak var panel: NSWindow?

  final class Anchor: NSView {
    weak var size: PanelSize?
    private var top: CGFloat?
    private var observers: [NSObjectProtocol] = []
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      observers.forEach { NotificationCenter.default.removeObserver($0) }
      observers = []
      guard let w = window else { return }
      if size != nil { TopAnchor.panel = w }
      w.setAnchorAttribute(.top, for: .vertical)
      top = w.frame.maxY
      let nc = NotificationCenter.default
      observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: nil) { [weak self, weak w] _ in
        MainActor.assumeIsolated { if let w { self?.top = w.frame.maxY } }   // открылась — здесь её верх
      })
      observers.append(nc.addObserver(forName: NSWindow.didResizeNotification, object: w, queue: nil) { [weak self, weak w] _ in
        MainActor.assumeIsolated {
          guard let w else { return }
          if let top = self?.top, abs(w.frame.maxY - top) > 0.5 { w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top)) }
          self?.size?.window(w.frame)
        }
      })
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
  }
}

/// Открыта ли панель с ⌥ — тогда в ней ещё «Выйти», как в меню macOS (без @State: макросы SwiftUI — только в Xcode).
private final class PanelUI: ObservableObject { @Published var optionHeld = false }

/// Строки панели одна под другой — ширина постоянная, 290 точек: как при двух экранах, фильме и строке плеера (просьба
/// пользователя 1.12: «ширину панельки сделаем одного размера… как при открытом 2 мониторе и включённом фильме, не
/// меньше, не больше»). Было в тот же день — по самой широкой строке (220–360): подписи меняются на глазах («LG HDR
/// QHD · Wi‑Fi», «вывожу видео…»), ширина прыгала 260 ↔ 270 раз в 1–2 с — «колбасит панельку»; до того — 310 всегда,
/// до 1.12 — 250. Длинная подпись обрезается, целиком — под мышью. Нужную высоту (всех строк) раскладка сообщает
/// PanelSize, а строки ставит сверху вниз своей высоты в то окно, что сейчас: что ниже края — ещё не видно.
private struct PanelRows: Layout {
  let width: CGFloat
  let size: PanelSize
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let need = CGSize(width: width, height: subviews.reduce(0) { $0 + $1.sizeThatFits(ProposedViewSize(width: width, height: nil)).height })
    DispatchQueue.main.async { [size] in size.measured(need) }   // из раскладки — не публиковать посреди неё
    return need
  }
  func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = b.minY
    for v in subviews {
      let h = v.sizeThatFits(ProposedViewSize(width: b.width, height: nil)).height
      v.place(at: CGPoint(x: b.minX, y: y), proposal: ProposedViewSize(width: b.width, height: h))
      y += h
    }
  }
}

/// Строки панели в окне того размера, что сейчас у PanelSize: сверху слева, что не влезло — обрезано.
private struct Sized<Content: View>: View {
  @ObservedObject var size: PanelSize
  let content: Content
  var body: some View {
    content.frame(width: size.shown?.width, height: size.shown?.height, alignment: .topLeading).clipped()
  }
}

/// Размер окна панели — плавно (просьба пользователя 1.12: «происходит всё рывками… плавности анимаций, когда окошко
/// расширяется, деформируется»; было — окно прыгало в новый размер, а 1.12 днём ещё и не сужалось, пока открыто).
/// Нужный размер — от раскладки (PanelRows; ширина с 1.12 постоянная — меняется высота); окно идёт к нему за 0,24 с —
/// мягко трогается и мягко встаёт (с «быстро в начале» первый шаг в пробнике был 20 точек — скачок), и выше, и ниже;
/// новая цель посреди пути — от того места, где оно сейчас. Окно меню само берёт размер SwiftUI — поэтому шаги идут
/// размером корня панели, 120 раз в секунду (экран MacBook — 120 Гц). Открыли панель — сразу в свой размер.
/// Каждый переход — строкой в журнал программы: сколько шагов окна, самый крупный, остались ли на месте верх и левый
/// край (верх держит TopAnchor) — плавность в живом окне видна по замеру.
@MainActor final class PanelSize: ObservableObject {
  static let duration = 0.24
  @Published private(set) var shown: CGSize?   // размер окна сейчас; nil — панель только открылась
  private var target: CGSize?
  private var from = CGSize.zero, start: CFTimeInterval = 0, timer: Timer?
  private var trace: [(t: CFTimeInterval, f: CGRect)] = [], traceFrom = CGSize.zero

  func measured(_ s: CGSize) {
    guard s != target else { return }
    target = s
    guard let cur = shown else { shown = s; return }
    if timer == nil { traceFrom = cur; trace = [] }
    from = cur
    start = CACurrentMediaTime()
    if timer == nil {
      let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.step() } }
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }
  }

  private func step() {
    guard let to = target else { return }
    let t = Swift.min(1, (CACurrentMediaTime() - start) / Self.duration)
    let k = t * t * (3 - 2 * t)
    let half = { (a: CGFloat, b: CGFloat) in ((a + (b - a) * k) * 2).rounded() / 2 }   // по полточки — пиксель Retina
    shown = CGSize(width: half(from.width, to.width), height: half(from.height, to.height))
    guard t >= 1 else { return }
    timer?.invalidate()
    timer = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.report(to) }   // последний шаг окна — следом
  }

  /// Окно сменило размер (TopAnchor) — для замера перехода.
  func window(_ f: CGRect) { trace.append((CACurrentMediaTime(), f)) }

  private func report(_ to: CGSize) {
    guard timer == nil, let a = trace.first, let z = trace.last else { trace = []; return }
    var big: CGFloat = 0
    for (p, q) in zip(trace, trace.dropFirst()) { big = Swift.max(big, abs(q.f.width - p.f.width), abs(q.f.height - p.f.height)) }
    let top = trace.allSatisfy { abs($0.f.maxY - a.f.maxY) < 0.5 }, left = trace.allSatisfy { abs($0.f.minX - a.f.minX) < 0.5 }
    AppLog.write(String(format: "панель: %.0f×%.0f → %.0f×%.0f — окно %d шагов за %.0f мс, самый крупный %.1f точки; верх %@, левый край %@",
                        traceFrom.width, traceFrom.height, to.width, to.height, trace.count, (z.t - a.t) * 1000, big,
                        top ? "на месте" : "сдвигался", left ? "на месте" : "сдвигался"))
    trace = []
  }

  func closed() {
    timer?.invalidate()
    timer = nil
    shown = nil
    target = nil
    trace = []
  }
}

/// Под мышью ли (для стеклянного круга кнопки).
private final class Hover: ObservableObject { @Published var on = false }

/// Низ панели (вариант 4 «Внизу кнопкой» с холста «Верхняя строка», выбор пользователя 1.12; было — сверху точка
/// состояния «Работает», ⏻ и ⚙ через вертикальные черты: «выбивается из общего дизайна», состояние не нужно — что с
/// каждым экраном, видно подписью в его строке): широкая кнопка «Выключить все экраны» / «Включить экраны» и круг ⚙ —
/// тем же стеклом, что пустые круги строк, под мышью светлее.
private struct FooterBar: View {
  let on: Bool
  let power: () -> Void
  let settings: () -> Void
  var body: some View {
    HStack(spacing: 8) {
      FooterButton(label: powerTitle, action: power) {
        HStack(spacing: 7) {
          Image(systemName: "power").font(.system(size: 11, weight: .semibold))
          Text(powerTitle).font(.system(size: 12))
        }
        .frame(maxWidth: .infinity)
      }
      FooterButton(label: L("PopkaDisplay Settings", "Настройки PopkaDisplay"), circle: true, action: settings) {
        Image(systemName: "gearshape").font(.system(size: 13, weight: .medium)).frame(width: 30)
      }
      .fixedSize()   // круг — в полный рост, сжимается широкая кнопка
    }
    .padding(.horizontal, 12).padding(.top, 9).padding(.bottom, 8)
  }
  private var powerTitle: String { on ? L("Turn Off All Screens", "Выключить все экраны") : L("Turn On Screens", "Включить экраны") }
}

private struct FooterButton<Label: View>: View {
  let label: String
  var circle = false
  let action: () -> Void
  @ViewBuilder let content: () -> Label
  @StateObject private var hover = Hover()
  var body: some View {
    Button(action: action) {
      content()
        .frame(height: 30)
        .foregroundStyle(Color.primary.opacity(0.85))
        .background(Capsule().fill(Color.primary.opacity(hover.on ? 0.24 : 0.14)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .clipShape(Capsule())
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { hover.on = $0 }
    .help(label)
    .accessibilityLabel(label)
  }
}

/// Строка экрана (вариант 1 «Экраны — что на каждом» с холста, выбор пользователя 30.11): значок, подпись, что на нём,
/// справа круги — что показать (вариант 3 «Круги» из 10 переключателей холста, выбор пользователя 30.11; было —
/// капсула [Mac | телефон | ⏻]: «кнопки выглядят очень плохо»): стол Mac, телефон; пока в плеере фильм — ещё ▶
/// (видео). Нажали выбранный — выключить: экран на заставку, видео — обратно в плеер, окно телефона на MacBook
/// закрывается (до 1.12 — свой круг ⏻, просьба пользователя: «выключать будем просто кликом на ту же иконку»). Пустой
/// круг — лёгкое стекло с тонкой обводкой, выбранный залит: Mac и ▶ — белым (▶ — как значки «ТВ» и «Планшет» в самом
/// PopkaTV, просьба пользователя 1.12; было — красным), телефон — розовым. Не выбран ни один — заставка. У планшета
/// рядом с именем — заряд (docs/TABLET.md, «Заряд»).
private struct ScreenRow: View {
  let symbol: String
  let title: String
  let note: String
  let options: [ScreenShows]
  let current: ScreenShows
  var battery: TabletBattery? = nil
  var book = false   // встроенный экран MacBook: он не выключается
  let pick: (ScreenShows) -> Void
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 21)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          Text(title).font(.system(size: 13))
          if let battery { BatteryBadge(b: battery) }
        }
        Text(note).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
      }
      .padding(.trailing, 10)   // до кругов — не меньше 20 точек (с промежутком строки): длинная подпись обрезается раньше
      .frame(maxWidth: .infinity, alignment: .leading)
      .help(note)   // не влезла — целиком под мышью
      HStack(spacing: 6) {
        ForEach(options, id: \.self) { o in circle(o) }
      }
      .fixedSize()        // круги — всегда в полный рост, сжимается подпись (было 30.11: «Mac» в капсуле — «Ma / c»)
      .layoutPriority(1)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(L("What's on screen: \(title)", "Что на экране: \(title)"))
    }
    .padding(.leading, 16).padding(.trailing, 12)
    .frame(height: 48)
  }

  private func circle(_ o: ScreenShows) -> some View {
    let sel = o == current, pink = ScreenRow.pinkFill(o)
    // выбранный ▶ — своим путём «обратно в плеер», выбранные Mac и телефон — «заставка»
    return Button {
      if sel && o == .mac && book { return }   // встроенный экран не выключается
      pick(sel && o != .video ? .off : o)
    } label: {
      Group {
        switch o {
        case .video: Image(systemName: "play.fill").font(.system(size: 10, weight: .bold)).offset(x: 1)   // треугольник — на глаз в центре
        default: Image(systemName: "macwindow").font(.system(size: 11, weight: .semibold))
        }
      }
      .frame(width: 26, height: 26)
      .foregroundStyle(sel ? (pink != nil ? .white : Color(nsColor: .windowBackgroundColor)) : Color.primary.opacity(0.8))
      .background(Circle().fill(sel ? (pink ?? Color.primary.opacity(0.85)) : Color.primary.opacity(0.14)))
      .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help(label(o, sel))
    .accessibilityLabel(label(o, sel))
    .accessibilityAddTraits(sel ? .isSelected : [])
  }
  private func label(_ o: ScreenShows, _ sel: Bool) -> String {
    switch o {
    case .video: return sel ? L("Video — back to the player", "Видео — обратно в плеер") : L("Video from the player — here", "Видео из плеера — сюда")
    default:
      return book ? L("Built-in display", "Встроенный экран")
        : sel ? L("Mac desktop — turn off, clock screensaver", "Стол Mac — выключить, заставка с часами") : L("Mac desktop", "Стол Mac")
    }
  }
}

private extension ScreenRow {
  /// Выбранный круг телефона — розовый (домашняя сборка); остальные выбранные — белые (nil).
  static func pinkFill(_ o: ScreenShows) -> Color? {
    return nil
  }
}

/// Строка плеера (вариант 2 «Строкой экрана» с холста «Плеер в панели», выбор пользователя 1.12) — как строка экрана:
/// значок, что играет (сериал — сезон и серия), справа три круга: ⏮ ⏭ — соседняя серия (у фильма и на краю сезона —
/// бледные), ⏯ — залит, как выбранный круг экрана.
private struct FilmRow: View {
  let np: NowPlaying
  let control: (String) -> Void
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "play.rectangle").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 21)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
        Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
      }
      .padding(.trailing, 10)   // до кругов — 20 точек, как у строк экранов
      .frame(maxWidth: .infinity, alignment: .leading)
      .help(np.series ? "\(title) — \(sub)" : title)
      HStack(spacing: 6) {
        circle("backward.end.fill", L("Previous episode", "Предыдущая серия"), on: np.canPrevious, filled: false) { control("previous") }
        circle(np.playing ? "pause.fill" : "play.fill", np.playing ? L("Pause", "Пауза") : L("Play", "Воспроизвести"), on: true, filled: true) { control("playpause") }
        circle("forward.end.fill", L("Next episode", "Следующая серия"), on: np.canNext, filled: false) { control("next") }
      }
      .fixedSize()
      .layoutPriority(1)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(L("Player", "Плеер"))
    }
    .padding(.leading, 16).padding(.trailing, 12)
    .frame(height: 48)
  }
  private var title: String { np.title.isEmpty ? (np.series ? L("Series", "Сериал") : L("Movie", "Фильм")) : np.title }
  private var sub: String {
    np.series ? L("Season \(np.season) · Episode \(np.episode)", "\(np.season) сезон · \(np.episode) серия") : L("movie", "фильм")
  }
  private func circle(_ symbol: String, _ label: String, on: Bool, filled: Bool, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 10, weight: .bold))
        .frame(width: 26, height: 26)
        .foregroundStyle(filled ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.8))
        .background(Circle().fill(filled ? Color.primary.opacity(0.85) : Color.primary.opacity(0.14)))
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(!on)
    .opacity(on ? 1 : 0.35)
    .help(label)
    .accessibilityLabel(label)
  }
}

/// Полоса времени под строкой плеера — как ползунок яркости по месту, но тонкая: прошло слева, длина справа, белая
/// ручка. Тащат — время слева идёт за пальцем, отпустили — плееру место (одна команда); пока плеер не сказал, что
/// он там (не дольше 3 с), полоса держит отпущенное место — не прыгает назад.
private struct TimelineRow: View {
  let np: NowPlaying
  let seek: (Double) -> Void
  @StateObject private var scrub = Scrub()
  var body: some View {
    let pos = scrub.value ?? np.position
    HStack(spacing: 9) {
      Text(TimelineRow.time(pos, long: np.duration >= 3600)).frame(minWidth: 34, alignment: .leading)
      TimelineSlider(value: pos, duration: np.duration, scrub: scrub, seek: seek)
      Text(TimelineRow.time(np.duration, long: np.duration >= 3600)).frame(minWidth: 34, alignment: .trailing)
    }
    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
    .padding(.horizontal, 16).padding(.bottom, 6)
    .frame(height: 30)
    .onChange(of: np.position) { _, now in
      guard let v = scrub.value, let at = scrub.released else { return }
      if abs(now - v) < 3 || Date().timeIntervalSince(at) > 3 { scrub.value = nil; scrub.released = nil }
    }
  }
  /// 07:34 — как в PopkaTV; час и больше — 1:12:05.
  static func time(_ t: Double, long: Bool) -> String {
    let s = max(0, Int(t)), h = s / 3600, m = s % 3600 / 60, r = s % 60
    return long ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%02d:%02d", m, r)
  }
}

/// Место, которое тащат (или только что отпустили) на полосе времени.
private final class Scrub: ObservableObject {
  @Published var value: Double?
  var released: Date?
}

private struct TimelineSlider: View {
  let value: Double, duration: Double
  @ObservedObject var scrub: Scrub
  let seek: (Double) -> Void
  var body: some View {
    GeometryReader { g in
      let knob: CGFloat = 12, w = g.size.width
      let x = duration > 0 ? (w - knob) * min(1, max(0, value / duration)) : 0
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.22)).frame(height: 4)
        Capsule().fill(Color.primary.opacity(0.9)).frame(width: x + knob / 2, height: 4)
        Circle().fill(.white)
          .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
          .frame(width: knob, height: knob).offset(x: x)
      }
      .frame(height: knob)
      .frame(maxHeight: .infinity)
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 0)
        .onChanged { v in
          guard duration > 0 else { return }
          scrub.released = nil
          scrub.value = min(duration, max(0, Double((v.location.x - knob / 2) / (w - knob)) * duration))
        }
        .onEnded { _ in
          guard let t = scrub.value else { return }
          scrub.released = Date()
          seek(t)
        })
    }
    .frame(height: 20)
    .accessibilityElement()
    .accessibilityLabel(L("Time in movie", "Время в фильме"))
    .accessibilityValue(L("\(TimelineRow.time(value, long: duration >= 3600)) of \(TimelineRow.time(duration, long: duration >= 3600))",
                          "\(TimelineRow.time(value, long: duration >= 3600)) из \(TimelineRow.time(duration, long: duration >= 3600))"))
    .accessibilityAdjustableAction { d in
      let t = min(duration, max(0, value + (d == .increment ? 10 : -10)))
      scrub.value = t; scrub.released = Date(); seek(t)
    }
  }
}

/// Заряд планшета рядом с его именем — как у устройств в меню Bluetooth macOS: процент и батарейка (заряжается — с
/// молнией; мало, без провода — красная).
private struct BatteryBadge: View {
  let b: TabletBattery
  var body: some View {
    HStack(spacing: 3) {
      Text(L("\(b.percent)%", "\(b.percent) %")).font(.system(size: 11)).monospacedDigit()
      Image(systemName: symbol).font(.system(size: 11))
        .foregroundStyle(low ? Color.red : Color.secondary)
    }
    .foregroundStyle(.secondary)
    .help(L("Tablet battery: \(b.percent)%", "Заряд планшета: \(b.percent) %")
          + (b.charging ? L(", charging", ", заряжается") : b.state == 3 ? L(", full", ", полностью") : b.onPower ? L(", plugged in", ", на проводе") : ""))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(L("Tablet battery \(b.percent)%", "Заряд планшета \(b.percent) %") + (b.charging ? L(", charging", ", заряжается") : ""))
  }
  private var low: Bool { b.percent <= 15 && !b.onPower }
  private var symbol: String {
    if b.charging || (b.onPower && b.percent >= 100) { return "battery.100percent.bolt" }
    switch b.percent { case ..<13: return "battery.0percent"; case ..<38: return "battery.25percent"; case ..<63: return "battery.50percent"
                       case ..<88: return "battery.75percent"; default: return "battery.100percent" }
  }
}

/// «Звук на монитор» — под яркостью монитора, своей строкой с переключателем (вариант «Звук 1» с холста, выбор
/// пользователя 24.11): включён — выход звука macOS — монитор Малинки (устройство PopkaDisplay), выключен — прежний.
private struct SoundRow: View {
  @Binding var on: Bool
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: on ? "speaker.wave.2.fill" : "speaker.slash.fill").font(.system(size: 13)).foregroundStyle(.secondary)
        .frame(width: 21)
        .accessibilityHidden(true)
      Text(L("Sound to Monitor", "Звук на монитор")).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
      Toggle(L("Sound to Monitor", "Звук на монитор"), isOn: $on).toggleStyle(.switch).labelsHidden().tint(.green).controlSize(.small)
    }
    .padding(.horizontal, 16).padding(.bottom, 6)
    .frame(height: 36)
    .help(L("Mac sound plays from the Raspberry Pi's monitor; volume — with the Mac's keys",
            "Звук Mac — из монитора Малинки; громкость — клавишами Mac"))
  }
}

/// Яркость экрана — сразу под его строкой, без черты (вариант 1 с холста, выбор пользователя 24.11): маленькое солнце
/// и ползунок — видно, чья это яркость. Есть, пока экран работает и приёмник сообщил яркость.
private struct BrightnessRow: View {
  @Binding var value: Double
  let label: String
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "sun.min").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 21)
        .accessibilityHidden(true)
      BrightnessSlider(value: $value, label: label)
    }
    .padding(.horizontal, 16).padding(.bottom, 6)
    .frame(height: 36)
  }
}

/// Широкая стеклянная кнопка — для того, что нужно сделать сейчас (сопрячь, разрешить, выйти).
private struct WideButton: View {
  let title: String
  var prominent = false
  let action: () -> Void
  var body: some View {
    Group {
      if prominent {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.glassProminent)
      } else {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.glass)
      }
    }
    .padding(.horizontal, 10).padding(.top, 6)
  }
}

/// Яркость — как на рисунке: толстая дорожка, жёлтая часть — сколько, белая круглая ручка с тенью.
private struct BrightnessSlider: View {
  @Binding var value: Double   // 0…100
  let label: String
  var body: some View {
    GeometryReader { g in
      let knob: CGFloat = 18, w = g.size.width, x = (w - knob) * value / 100
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.12)).frame(height: 8)
        Capsule().fill(Color(red: 1.0, green: 0.8, blue: 0.0)).frame(width: x + knob / 2, height: 8)
        Circle().fill(.white)
          .shadow(color: .black.opacity(0.28), radius: 2.5, y: 1)
          .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 0.5))
          .frame(width: knob, height: knob).offset(x: x)
      }
      .frame(height: knob)
      .frame(maxHeight: .infinity)
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 0).onChanged { v in
        value = min(100, max(0, Double((v.location.x - knob / 2) / (w - knob)) * 100))
      })
    }
    .frame(height: 24)
    .accessibilityElement()
    .accessibilityLabel(label)
    .accessibilityValue("\(Int(value)) %")
    .accessibilityAdjustableAction { d in
      value = d == .increment ? min(100, value + 5) : max(0, value - 5)
    }
  }
}

/// Значок в строке меню (и задержка рядом, если включено в настройках).
struct MenuLabel: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    let kind: IconKind = {
      let screens = m.activeScreens
      if screens.isEmpty, m.showsElsewhere { return .on }   // показывается видео (или стол телефона)
      guard m.power, !screens.isEmpty else { return .off }
      if screens.contains(where: { if case .running = $0.state { return true }; return false }) {
        return screens.contains { $0.stats.lost > 2 } ? .attention : .on
      }
      for x in screens {
        switch x.state {
        case .pairing(.needed), .pairing(.failed), .stopped(_?), .capturePermissionNeeded: return .attention
        default: break
        }
      }
      return .connecting
    }()
    HStack(spacing: 4) {
      Image(nsImage: MenuIcon.image(kind))
      if m.lagInMenuBar, case .running = m.state, let l = m.stats.lagMs { Text(String(format: L("%.0f ms", "%.0f мс"), l)).monospacedDigit() }
    }
  }
}

extension AppModel {
  /// Включённые экраны (строки «Монитор» и «Планшет» при включённом питании) — для состояния в панели и значка.
  var activeScreens: [(name: String, state: EngineState, stats: EngineStats)] {
    guard power else { return [] }
    var r: [(name: String, state: EngineState, stats: EngineStats)] = []
    if monitorOn { r.append((mode?.name ?? chosenPi?.monitor ?? L("Raspberry Pi monitor", "Монитор Малинки"), state, stats)) }
    if tabletOn { r.append((tabletMode?.name ?? chosenTablet?.monitor ?? L("Tablet", "Планшет"), tabletState, tabletStats)) }
    return r
  }
  /// Без экранов Mac что-то показывается: видео на экране (или стол телефона) — значок «работает».
  var showsElsewhere: Bool {
    return !videoOn.isEmpty
  }
}

extension EngineState {
  var isRunning: Bool { if case .running = self { return true }; return false }
}

extension EngineStats {
  /// Провалы Wi-Fi: потери или задержка дольше 45 мс.
  var wifiBad: Bool { lost > 2 || (lagMs ?? 0) > 45 }
}

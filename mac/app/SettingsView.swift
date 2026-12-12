// Окно настроек — вариант 3 с холста «Настройки PopkaDisplay — 10 вариантов» («Капсула со значками», выбор пользователя
// 30.11; до него в тот же день — 8 «Плитки» и 2 «Стекло»): в одной полосе с кнопками окна — капсула из значков разделов,
// выбранный — синим; под ней крупный заголовок раздела, строка про устройство с точкой «в сети» и группы строк на светлой
// подложке — родные переключатели, сегменты и ползунки, меню — синим текстом. Окно 520 в ширину, высота — по разделу.
// Пояснений под строками нет. «Забыть» Малинку или планшет — в «⋯» у заголовка; запись прогона, проверочная картинка и
// задержка у значка (для замеров) — в «О программе», пока нажата ⌥.
import AppKit
import SwiftUI

/// Выбранный раздел — помнится, как в Системных настройках (без @State: макросы SwiftUI есть только в Xcode).
/// Один на программу: окно настроек одно, а снимки окна (mac/probes/settings_shot.swift) листают разделы сами.
final class SettingsNav: ObservableObject {
  static let shared = SettingsNav()
  @Published var section: SettingsSection {
    didSet { UserDefaults.standard.set(section.rawValue, forKey: "settingsSection") }
  }
  init() { section = SettingsSection(rawValue: UserDefaults.standard.string(forKey: "settingsSection") ?? "") ?? .general }
}

enum SettingsSection: String, CaseIterable, Identifiable {
  case general, monitor, tablet, input, network, about
  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: L("General", "Основные")
    case .monitor: L("Monitor", "Монитор")
    case .tablet: L("Tablet", "Планшет")
    case .input: L("Mouse & Keyboard", "Мышь и клавиатура")
    case .network: L("Network", "Сеть")
    case .about: L("About", "О программе")
    }
  }
  var symbol: String {
    ["general": "slider.horizontal.3", "monitor": "display", "tablet": "ipad.landscape", "input": "computermouse",
     "network": "wifi", "about": "info.circle"][rawValue]!
  }
}

struct SettingsView: View {
  @EnvironmentObject var m: AppModel
  @ObservedObject private var nav = SettingsNav.shared

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      switch nav.section {
      case .general: GeneralPane()
      case .monitor: MonitorPane()
      case .tablet: TabletPane()
      case .input: InputPane()
      case .network: NetworkPane()
      case .about: AboutPane()
      }
    }
    .padding(.horizontal, Layout.margin).padding(.top, 6).padding(.bottom, Layout.margin)
    .frame(width: Layout.window, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)   // высота окна — по разделу
    .toolbar {
      ToolbarItem(placement: .principal) { SectionTabs(section: $nav.section) }
        .sharedBackgroundVisibility(.hidden)   // своя капсула — без стеклянной подложки панели
    }
    .toolbar(removing: .title)
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    .containerBackground(Palette.window, for: .window)
    .navigationTitle(nav.section.title)
    .background(WindowStyle())
    .environmentObject(m)
  }
}

private enum Layout {
  static let window: CGFloat = 520, margin: CGFloat = 20, gap: CGFloat = 8
  static let content = window - 2 * margin
}

/// Разделы — значками в капсуле, выбранный — синим кружком-капсулой; подпись — в подсказке.
private struct SectionTabs: View {
  @Binding var section: SettingsSection
  var body: some View {
    HStack(spacing: 2) {
      ForEach(SettingsSection.allCases) { s in
        let sel = s == section
        Button { section = s } label: {
          Image(systemName: s.symbol).font(.system(size: 14, weight: .medium))
            .foregroundStyle(sel ? Color.white : Color.primary.opacity(0.7))
            .frame(width: 36, height: 28)
            .background(Capsule().fill(sel ? Color.accentColor : Color.clear)
              .shadow(color: Color.accentColor.opacity(sel ? 0.35 : 0), radius: 3, y: 2))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(s.title)
        .accessibilityLabel(s.title)
        .accessibilityAddTraits(sel ? .isSelected : [])
      }
    }
    .padding(3)
    .background(Capsule().fill(Palette.well).overlay(Capsule().stroke(Color.primary.opacity(0.05), lineWidth: 0.5)))
  }
}

/// Окно настроек: кнопки окна и капсула разделов — в одной полосе (у окна настроек SwiftUI панель — под строкой
/// заголовка), заголовка нет, полоса — цвета окна.
private struct WindowStyle: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView { Tuner() }
  func updateNSView(_ v: NSView, context: Context) {}
  final class Tuner: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let w = window else { return }
      w.toolbarStyle = .unified
      w.titleVisibility = .hidden
      w.titlebarAppearsTransparent = true
    }
  }
}

// MARK: заголовок, группы и строки

/// Цвета — свои у светлой и тёмной темы: фон окна, подложка группы строк, лунка капсулы разделов.
private enum Palette {
  static let window = dyn(0xFFFFFF, 0x1E1E20)
  static let box = dyn(0xF5F5F7, 0x2A2A2D)
  static let well = dyn(0xF0F0F2, 0x2C2C2F)
  private static func dyn(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
      let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
      return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    })
  }
}

/// Заголовок раздела крупно; под ним — строка про устройство (dot: зелёная — в сети, серая — нет, nil — без точки);
/// forget — «⋯» справа: забыть сопряжение.
private struct Title: View {
  let text: String
  var sub: String?
  var dot: Bool?
  var forget: [(title: String, action: () -> Void)] = []
  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Text(text).font(.system(size: 22, weight: .bold))
        Spacer()
        if !forget.isEmpty {
          Menu {
            ForEach(forget.indices, id: \.self) { i in Button(forget[i].title, action: forget[i].action) }
          } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
              .frame(width: 26, height: 26).background(Circle().fill(Palette.box)).contentShape(Circle())
          }
          .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel(L("More", "Ещё"))
        }
      }
      if let sub {
        HStack(spacing: 6) {
          if let dot { Circle().fill(dot ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7) }
          Caption(text: sub).lineLimit(1)
        }
      }
    }
    .padding(.bottom, 14)
  }
}

/// Группа строк на светлой подложке.
private struct Box<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    VStack(spacing: 0) { content }
      .frame(maxWidth: .infinity)
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.box))
  }
}

/// Подпись над группой.
private struct Header: View {
  let text: String
  var body: some View {
    Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
      .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
  }
}

/// Строка: подпись слева, управление справа; line — черта сверху (у всех строк группы, кроме первой).
private struct Row<Control: View>: View {
  let title: String
  var line = true
  @ViewBuilder var control: Control
  var body: some View {
    HStack(spacing: 12) {
      Text(title).font(.system(size: 13)).lineLimit(1).fixedSize()
      Spacer(minLength: 8)
      control
    }
    .padding(.horizontal, 12)
    .frame(minHeight: 34)
    .overlay(alignment: .top) { if line { Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1) } }
  }
}

/// Строка с выключателем.
private struct SwitchRow: View {
  let title: String
  var line = true
  @Binding var on: Bool
  var body: some View {
    Row(title: title, line: line) { Toggle(title, isOn: $on).toggleStyle(.switch).labelsHidden().controlSize(.small) }
  }
}

/// Строка с меню — выбранное синим текстом со стрелками, как в Системных настройках.
private struct MenuRow<V: Hashable>: View {
  let title: String
  var line = true
  @Binding var value: V
  let options: [(V, String)]
  var body: some View {
    Row(title: title, line: line) {
      Menu {
        Picker(title, selection: $value) { ForEach(options.indices, id: \.self) { i in Text(options[i].1).tag(options[i].0) } }
          .pickerStyle(.inline).labelsHidden()
      } label: {
        HStack(spacing: 4) {
          Text(options.first { $0.0 == value }?.1 ?? "").font(.system(size: 13))
          Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
        }
        .foregroundStyle(Color.accentColor)
        .contentShape(Rectangle())
      }
      .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel(title)
    }
  }
}

/// Строка с сегментами.
private struct SegmentRow<V: Hashable>: View {
  let title: String
  var line = true
  @Binding var value: V
  let options: [(V, String)]
  var body: some View {
    Row(title: title, line: line) {
      Picker(title, selection: $value) { ForEach(options.indices, id: \.self) { i in Text(options[i].1).tag(options[i].0) } }
        .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
    }
  }
}

/// Строка с ползунком; text — значение справа от него.
private struct SliderRow: View {
  let title: String
  var line = true
  @Binding var value: Double
  var range: ClosedRange<Double> = 0...1
  var text = ""
  var body: some View {
    Row(title: title, line: line) {
      HStack(spacing: 10) {
        Slider(value: $value, in: range).labelsHidden().controlSize(.small).frame(width: 140)
        if !text.isEmpty { Text(text).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().frame(width: 30, alignment: .trailing) }
      }
    }
  }
}

private struct Caption: View {
  let text: String
  var body: some View { Text(text).font(.system(size: 11)).foregroundStyle(.secondary) }
}

/// Сопряжённые Малинки и планшеты (ключ планшета — 130 знаков) — для «Забыть» в «⋯».
private func paired(tablet: Bool) -> [PairedStore.Pi] { PairedStore.shared.list.filter { ($0.key.count == 130) == tablet } }

// MARK: Основные

private struct GeneralPane: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    Title(text: L("General", "Основные"))
    Box {
      SwitchRow(title: L("Open at Login", "Открывать при входе"), line: false,
                on: Binding(get: { m.launchAtLogin }, set: { m.launchAtLogin = $0; m.objectWillChange.send() }))
      SwitchRow(title: L("Turn On at Launch", "Включать при запуске"), on: $m.autoStart)
      Row(title: L("Turn On and Off", "Включить и выключить")) {
        Text("⌥⌘D").font(.system(size: 12)).padding(.horizontal, 7).padding(.vertical, 2)
          .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
      }
      // подпись — на обоих языках: найти её можно, на каком бы языке ни была программа
      MenuRow(title: "Language / Язык", value: $m.language, options: Lang.allCases.map { ($0, $0.title) })
    }
    HStack {
      Spacer()
      Button(L("Quit PopkaDisplay", "Выйти из PopkaDisplay")) { m.quit() }
    }
    .padding(.top, 12)
  }
}

// MARK: Монитор

private struct MonitorPane: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    Title(text: L("Monitor", "Монитор"), sub: device, dot: online,
          forget: paired(tablet: false).map { p in
            let name = p.name.hasSuffix(".local") ? String(p.name.dropLast(6)) : p.name
            return (title: L("Forget \(name)", "Забыть \(name)"), action: { m.forget(p.key) })
          })
    Box {
      MenuRow(title: L("Resolution", "Разрешение"), line: false, value: $m.retina,
              options: [(false, L("Same as monitor", "Как монитор")), (true, L("Larger, Retina", "Крупнее, Retina"))])
      MenuRow(title: L("Rotation", "Поворот"), value: $m.rotation,
              options: [(0, L("Standard", "Стандартно")), (90, L("90° clockwise", "90° по часовой")), (180, "180°"),
                        (270, L("270° counterclockwise", "270° против часовой"))])
      SegmentRow(title: L("Quality", "Качество"), value: $m.quality, options: Quality.allCases.map { ($0, $0.title) })
      SwitchRow(title: L("Cursor as a separate layer", "Курсор отдельным слоем"), on: $m.cursorLayer)
    }
    Header(text: L("MacBook lid", "Крышка MacBook"))
    Box {
      SwitchRow(title: L("Opened — monitor turns off", "Открыли — монитор гаснет"), line: false, on: $m.piLid.openOff)
      SwitchRow(title: L("Closed — turns on", "Закрыли — включается"), on: $m.piLid.closeOn)
    }
    Header(text: L("When not streaming", "Без трансляции"))
    Box {
      SegmentRow(title: L("Monitor", "Монитор"), line: false, value: $m.idle.dim,
                 options: [(true, L("Dim", "Приглушить")), (false, L("Turn off", "Выключить"))])
      MenuRow(title: L("After", "Через"), value: $m.idle.delay, options: PiIdle.delays.map { d in (d, PiIdle.title(d)) })
      if m.idle.dim {
        SliderRow(title: L("Brightness", "Яркость"), value: Binding(get: { Double(m.idle.percent) }, set: { m.idle.percent = Int(($0 / 5).rounded()) * 5 }),
                  range: 0...100, text: L("\(m.idle.percent)%", "\(m.idle.percent) %"))
      }
    }
    if m.idle.dim, case .running = m.state, m.brightness == nil {
      Caption(text: L("The monitor doesn't answer over DDC/CI — it will turn off instead of dimming",
                      "Монитор не отвечает по DDC/CI — вместо приглушения выключится")).padding(.horizontal, 12).padding(.top, 6)
    }
    PiPowerOff()
  }

  /// «LG HDR QHD · 32″ · 2560 × 1440 · 75 Гц»
  private var device: String {
    let name = m.mode?.name ?? m.chosenPi?.monitor ?? L("Raspberry Pi monitor", "Монитор Малинки")
    guard let mode = m.mode else {
      return m.chosenPi == nil ? L("Raspberry Pi not found", "Малинка не найдена") : L("\(name) · not connected", "\(name) · не подключён")
    }
    var parts = [name]
    if mode.mmW > 0, mode.mmH > 0 { parts.append("\(Int((hypot(Double(mode.mmW), Double(mode.mmH)) / 25.4).rounded()))″") }
    parts.append("\(mode.width) × \(mode.height)")
    parts.append(String(format: L("%.0f Hz", "%.0f Гц"), mode.refreshHz))
    return parts.joined(separator: " · ")
  }
  private var online: Bool {
    if case .running = m.state { return true }
    return m.chosenPi != nil
  }
}

/// «Выключить Малинку»: она завершит систему — потом её можно выдернуть из розетки (docs/PI.md, «Выключить»).
private struct PiPowerOff: View {
  @EnvironmentObject var m: AppModel
  @State private var asking = false
  var body: some View {
    Header(text: L("Raspberry Pi", "Малинка"))
    Box {
      Row(title: L("Shut Down Raspberry Pi", "Выключить Малинку"), line: false) {
        Button(L("Shut Down…", "Выключить…")) { asking = true }
          .controlSize(.small)
          .disabled(!m.piReachable || m.piPowerOffAt != nil)
      }
    }
    .confirmationDialog(L("Shut down the Raspberry Pi?", "Выключить Малинку?"), isPresented: $asking) {
      Button(L("Shut Down", "Выключить"), role: .destructive) { m.powerOffPi() }
    } message: {
      Text(L("The monitor will go dark. To turn the Raspberry Pi back on, unplug it and plug it in again.",
             "Монитор погаснет. Чтобы снова включить Малинку — выдерните её из розетки и вставьте обратно."))
    }
    Caption(text: caption).padding(.horizontal, 12).padding(.top, 6)
  }
  private var caption: String {
    if m.piPowerOffAt != nil {
      return L("Shutting down. Once the green light stops blinking (about 10 s), it's safe to unplug.",
               "Выключается. Когда зелёный огонёк перестанет мигать (секунд 10), её можно выдернуть из розетки.")
    }
    if !m.piReachable { return L("The Raspberry Pi isn't connected", "Малинка не на связи") }
    return L("So you can safely unplug it", "Чтобы безопасно выдернуть её из розетки")
  }
}

// MARK: Планшет

private struct TabletPane: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    Title(text: L("Tablet", "Планшет"), sub: device, dot: online,
          forget: paired(tablet: true).map { p in (title: L("Forget Tablet", "Забыть планшет"), action: { m.forget(p.key) }) })
    Box {
      HStack(alignment: .top, spacing: 0) {
        ForEach(VirtualScreen.tabletPoints, id: \.self) { p in
          SizeChoice(points: p, selected: m.tabletPoints == p) { m.tabletPoints = p }.frame(maxWidth: .infinity)
        }
      }
      .padding(.vertical, 12)
      SwitchRow(title: L("Rotate with the sensor", "Поворачивать по датчику"), on: $m.tabletAutoRotate)
    }
    Header(text: L("MacBook lid", "Крышка MacBook"))
    Box {
      SwitchRow(title: L("Opened — tablet turns off", "Открыли — планшет гаснет"), line: false, on: $m.tabletLid.openOff)
      SwitchRow(title: L("Closed — turns on", "Закрыли — включается"), on: $m.tabletLid.closeOn)
    }
  }

  /// «Galaxy Tab S5e · 10,5″ · 2560 × 1600 · 60 Гц · USB»
  private var device: String {
    let name = m.tabletMode?.name ?? m.chosenTablet?.monitor ?? L("Tablet", "Планшет")
    guard let mode = m.tabletMode else {
      return m.chosenTablet == nil ? L("Tablet not found", "Планшет не найден") : L("\(name) · not connected", "\(name) · не подключён")
    }
    var parts = [name]
    if mode.mmW > 0, mode.mmH > 0 {
      let inch = String(format: "%.1f″", hypot(Double(mode.mmW), Double(mode.mmH)) / 25.4)
      parts.append(L(inch, inch.replacingOccurrences(of: ".", with: ",")))
    }
    parts.append("\(mode.width) × \(mode.height)")
    parts.append(String(format: L("%.0f Hz", "%.0f Гц"), mode.refreshHz))
    if case .running = m.tabletState { parts.append(m.tabletStats.viaUsb ? "USB" : "Wi‑Fi") }
    return parts.joined(separator: " · ")
  }
  private var online: Bool {
    if case .running = m.tabletState { return true }
    return !m.tablets.isEmpty
  }
}

/// Размер стола планшета — миниатюра экрана, «строки текста» тем крупнее, чем меньше точек; под ней — подпись
/// (холст «Настройки — Планшет: размер стола»).
private struct SizeChoice: View {
  let points: Int
  let selected: Bool
  let pick: () -> Void
  var body: some View {
    Button(action: pick) {
      VStack(spacing: 5) {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(LinearGradient(colors: [Color(red: 0.23, green: 0.16, blue: 0.36), Color(red: 0.14, green: 0.13, blue: 0.23)],
                               startPoint: .topLeading, endPoint: .bottomTrailing))
          .overlay(alignment: .topLeading) { lines.padding(6) }
          .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: selected ? 2.5 : 1))
          .frame(width: 64, height: 40)
          .clipped()
        Text(title).font(.system(size: 11, weight: selected ? .semibold : .regular))
        Text(sub).font(.system(size: 10)).foregroundStyle(.secondary)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(title) \(sub)")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
  private var lines: some View {
    let t = max(3.0, 14.0 * 1280 / Double(points))   // «высота строки» на миниатюре
    return VStack(alignment: .leading, spacing: max(2, t / 3)) {
      ForEach(0..<max(2, Int(16 / t) + 1), id: \.self) { i in
        Capsule().fill(Color.white.opacity(0.55)).frame(width: 52 * (0.6 - Double((i * 9) % 25) / 100), height: max(1, t / 4))
      }
    }
  }
  private var title: String {
    switch points { case 1280: return L("Larger", "Крупнее"); case 2560: return L("More space", "Больше места"); default: return " " }
  }
  private var sub: String { points == 2560 ? "2560 × 1600" : L("looks like \(points) × \(points * 10 / 16)", "как \(points) × \(points * 10 / 16)") }
}

// MARK: Мышь и клавиатура

private struct InputPane: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    Title(text: L("Mouse & Keyboard", "Мышь и клавиатура"), sub: devices, dot: m.piInput)
    Box {
      SwitchRow(title: L("Raspberry Pi mouse and keyboard", "Мышь и клавиатура Малинки"), line: false, on: $m.piInput)
      if m.piInput && !(PiMouse.allowed && !m.inputNeedsPermission) {
        Row(title: L("Accessibility access needed", "Нужен «Универсальный доступ»")) {
          Button(L("Open…", "Открыть…")) { m.openAccessibilitySettings() }.controlSize(.small)
        }
      }
    }
    Group {
      Header(text: L("Mouse", "Мышь"))
      Box {
        SliderRow(title: L("Tracking speed", "Скорость курсора"), line: false, value: $m.input.speed)
        SwitchRow(title: L("Acceleration", "Ускорение"), on: $m.input.acceleration)
        SegmentRow(title: L("Primary button", "Основная кнопка"), value: $m.input.primaryRight,
                   options: [(false, L("Left", "Левая")), (true, L("Right", "Правая"))])
        MenuRow(title: L("Side buttons", "Боковые кнопки"), value: $m.input.sideBack,
                options: [(true, L("Back and Forward", "Назад и вперёд")), (false, L("Buttons 4 and 5", "Кнопки 4 и 5"))])
      }
      Header(text: L("Wheel", "Колесо"))
      Box {
        SliderRow(title: L("Scrolling speed", "Скорость прокрутки"), line: false, value: $m.input.scrollSpeed)
        SegmentRow(title: L("Direction", "Направление"), value: $m.input.natural,
                   options: [(true, L("Natural", "Естественное")), (false, L("Like Windows", "Как в Windows"))])
        SwitchRow(title: L("Smooth scrolling", "Плавная прокрутка"), on: $m.input.smooth)
      }
      Header(text: L("Keyboard", "Клавиатура"))
      Box { SwitchRow(title: L("PC keyboard: ⌘ next to Space", "Клавиатура ПК: ⌘ у пробела"), line: false, on: $m.input.pcSwap) }
    }
    .disabled(!m.piInput)
  }

  /// «У raspberrypi: CX 2.4G Wireless Receiver, Magic Keyboard» — без повторов: части одного приёмника (мышь,
  /// мультимедийные клавиши) зовутся его именем с припиской.
  private var devices: String {
    guard case .running = m.state else { return L("They control the Mac even without a screen", "Управляют Mac и без экрана") }
    let names = m.inputDevices.sorted { $0.name.count < $1.name.count }.map(\.name)
    var shown: [String] = []
    for n in names where !shown.contains(where: { n.hasPrefix($0) }) { shown.append(n) }
    let pi = m.piName.isEmpty ? m.chosenPi?.name : m.piName
    if shown.isEmpty {
      return pi.map { L("Nothing is connected to \($0)", "К \($0) ничего не подключено") }
        ?? L("Nothing is connected to the Raspberry Pi", "К Малинке ничего не подключено")
    }
    return L("On \(pi ?? "Raspberry Pi"): ", "У \(pi ?? "Малинки"): ") + shown.joined(separator: ", ")
  }
}

// MARK: Сеть

private struct NetworkPane: View {
  @EnvironmentObject var m: AppModel
  var body: some View {
    Title(text: L("Network", "Сеть"), sub: L("Mac Wi‑Fi: ", "Wi‑Fi Mac: ") + m.wifi)
    Box {
      SwitchRow(title: L("Turn off AWDL", "Выключать AWDL"), line: false, on: $m.awdlOff)
      Row(title: L("Encryption", "Шифрование")) {
        HStack(spacing: 5) {
          Image(systemName: "checkmark").foregroundStyle(.green)
          Text(L("On", "Включено")).foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
      }
    }
    if m.awdlOff && !m.awdlRule {
      Header(text: L("Permission needed — run this in Terminal (you type the password, once)",
                     "Нужно разрешение — выполните в Терминале (пароль вводите вы, один раз)"))
      Box {
        HStack {
          Text(AwdlGuard.ruleCommand).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            .textSelection(.enabled)
          Button(L("Copy", "Скопировать")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(AwdlGuard.ruleCommand, forType: .string) }
          Button(L("Check", "Проверить")) { m.checkAwdlRule() }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
      }
    }
  }
}

// MARK: О программе

/// Ссылки автора — из его профиля на GitHub (соцсети и FUNDING.yml).
private enum AuthorLinks {
  static let github = URL(string: "https://github.com/PopaSpinka")!
  static let youtube = URL(string: "https://www.youtube.com/@PopaSpinka")!
  static let sponsors = URL(string: "https://github.com/sponsors/PopaSpinka")!
  static let boosty = URL(string: "https://boosty.to/popaspinka")!
  static let coffee = URL(string: "https://www.buymeacoffee.com/popaspinka")!
}

private struct AboutPane: View {
  @EnvironmentObject var m: AppModel
  @StateObject private var option = OptionKey()
  private var running: Bool { if case .running = m.state { return true }; return false }
  private let half = (Layout.content - Layout.gap) / 2, third = (Layout.content - 2 * Layout.gap) / 3

  var body: some View {
    HStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text("PopkaDisplay").font(.system(size: 22, weight: .bold))
        Caption(text: L("Version ", "Версия ") + "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")")
      }
    }
    .padding(.bottom, 16)
    HStack(spacing: Layout.gap) {
      LinkCard(title: "GitHub", url: AuthorLinks.github, width: half) {
        Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 17, weight: .semibold))
      }
      LinkCard(title: "YouTube", url: AuthorLinks.youtube, width: half) {
        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(red: 1, green: 0.23, blue: 0.19)).frame(width: 24, height: 17)
          .overlay(Image(systemName: "play.fill").font(.system(size: 8)).foregroundStyle(.white))
      }
    }
    Header(text: L("Support", "Поддержать"))
    HStack(spacing: Layout.gap) {
      LinkCard(title: "Sponsors", url: AuthorLinks.sponsors, width: third) {
        Image(systemName: "heart.fill").font(.system(size: 18)).foregroundStyle(Color(red: 0.84, green: 0.25, blue: 0.56))
      }
      LinkCard(title: "Boosty", url: AuthorLinks.boosty, width: third) {
        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 0.95, green: 0.37, blue: 0.17)).frame(width: 22, height: 22)
          .overlay(Text("B").font(.system(size: 13, weight: .bold)).foregroundStyle(.white))
      }
      LinkCard(title: L("Coffee", "Кофе"), url: AuthorLinks.coffee, width: third) {
        Image(systemName: "cup.and.saucer.fill").font(.system(size: 17)).foregroundStyle(Color(red: 0.61, green: 0.4, blue: 0.19))
      }
    }
    if option.held {   // для замеров — как «Выйти» с ⌥ в панели
      Header(text: L("For measurements", "Для замеров"))
      HStack(spacing: 8) {
        ActionChip(title: L("Record a run…", "Записать прогон…"), symbol: "record.circle", action: { m.saveTrace() }).disabled(!running)
        ActionChip(title: m.testPattern == nil ? L("Test pattern", "Картинка") : L("Remove pattern", "Убрать картинку"),
                   symbol: "checkerboard.rectangle", action: { m.toggleTestPattern() }).disabled(!running)
        ActionChip(title: m.lagInMenuBar ? L("Hide lag by icon", "Без задержки у значка") : L("Lag by icon", "Задержка у значка"),
                   symbol: "timer",
                   action: { m.lagInMenuBar.toggle() })
      }
    }
  }
}

/// Ссылка карточкой: значок над подписью, на светлой подложке.
private struct LinkCard<Icon: View>: View {
  let title: String
  let url: URL
  let width: CGFloat
  @ViewBuilder var icon: Icon
  var body: some View {
    Button { NSWorkspace.shared.open(url) } label: {
      VStack(spacing: 6) {
        icon.frame(height: 22)
        Text(title).font(.system(size: 12, weight: .medium))
      }
      .frame(width: width, height: 64)
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.box))
      .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    .buttonStyle(.plain)
    .help(url.absoluteString)
    .accessibilityLabel(title)
  }
}

/// Кнопка капсулой — для замеров.
private struct ActionChip: View {
  let title: String
  let symbol: String
  let action: () -> Void
  @Environment(\.isEnabled) private var enabled
  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: symbol).font(.system(size: 12))
        Text(title).font(.system(size: 12))
      }
      .padding(.horizontal, 12).frame(height: 28)
      .background(Capsule().fill(Palette.box))
      .contentShape(Capsule())
      .opacity(enabled ? 1 : 0.45)
    }
    .buttonStyle(.plain)
  }
}

/// Нажата ли ⌥ — сейчас, пока окно открыто.
private final class OptionKey: ObservableObject {
  @Published var held = NSEvent.modifierFlags.contains(.option)
  private var monitor: Any?
  init() {
    monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
      self?.held = e.modifierFlags.contains(.option)
      return e
    }
  }
  deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

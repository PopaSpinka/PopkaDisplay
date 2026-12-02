// Крышка MacBook для программы (docs/APP.md, «Крышка»): закрыли или открыли — сразу, по сообщению питания macOS
// (IOPMrootDomain, «состояние крышки сменилось»); запасной опрос раз в 0,5 с — на случай, если сообщение не придёт. Правило у каждого экрана своё (Настройки → Монитор,
// Планшет): открыли — экран гаснет (последняя картинка растворяется в обоях с часами, дальше — ждущий режим); закрыли —
// включается сам, и стол Mac — на нём; на экране видео — оно идёт дальше.
import Foundation
import IOKit
import IOKit.ps

/// Что делать экрану с крышкой.
struct LidRules: Codable, Equatable {
  var openOff = false   // открыли крышку, а картинка шла на этот экран — выключить его
  /// Закрыли крышку, а экран выключен — включить (и выключенный вами — кнопкой питания, ⌥⌘D, строкой в панели). На
  /// экране видео — не трогать: оно идёт дальше, пробел и Esc у Малинки управляют им (docs/VIDEO.md).
  var closeOn = false

  init() {}
  init(closeOn: Bool) { self.closeOn = closeOn }
  /// Сохранённое раньше — без каких-то полей (синтезированный разбор такое отверг бы, и правила сбросились бы); лишние
  /// (переключатели, убранные 29.11) — пропускаются.
  init(from d: Decoder) throws {
    let c = try d.container(keyedBy: CodingKeys.self)
    openOff = try c.decodeIfPresent(Bool.self, forKey: .openOff) ?? false
    closeOn = try c.decodeIfPresent(Bool.self, forKey: .closeOn) ?? false
  }
}

@MainActor
final class LidWatch {
  /// Крышку закрыли (true) или открыли (false) — на главной очереди.
  var onChange: ((Bool) -> Void)?
  private var port: IONotificationPortRef?
  private var note: io_object_t = 0
  private var closed = Waker.lidClosed()
  /// Когда закрыли (nowNs; 0 — при запуске программы уже была закрыта или открыта).
  private(set) var closedAt: UInt64 = 0
  private var poll: Timer?
  /// Перестройки экранов за 8 с после крышки — одной строкой в журнал (как macOS двигает экраны; docs/APP.md, «Крышка»).
  private let events = DisplayEvents()
  private var eventsSince: UInt64 = 0, eventsWhat = ""
  private var eventsDone: DispatchWorkItem?

  /// kIOPMMessageClamshellStateChange = iokit_family_msg(sub_iokit_powermanagement, 0x100): в Swift макрос не виден.
  private static let clamshellMessage: UInt32 = 0xE003_4100

  func start() {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0, let p = IONotificationPortCreate(kIOMainPortDefault) else { return }
    defer { IOObjectRelease(root) }
    IONotificationPortSetDispatchQueue(p, .main)
    port = p
    let r = IOServiceAddInterestNotification(p, root, kIOGeneralInterest, { ref, _, type, _ in
      guard type == LidWatch.clamshellMessage, let ref else { return }
      let me = Unmanaged<LidWatch>.fromOpaque(ref).takeUnretainedValue()
      MainActor.assumeIsolated { me.check("по сообщению macOS") }
    }, Unmanaged.passUnretained(self).toOpaque(), &note)
    if r != KERN_SUCCESS { AppLog.write("крышка: сообщений macOS не будет (\(r)) — только опрос") }
    poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.check("опросом") }
    }
  }

  /// Состояние — из самой крышки (AppleClamshellState): сообщение бывает и без перемены (сон по крышке и т. п.).
  private func check(_ how: String) {
    let now = Waker.lidClosed()
    guard now != closed else { return }
    closed = now
    closedAt = now ? nowNs() : 0
    AppLog.write("крышку \(now ? "закрыли" : "открыли") — заметила \(how)")
    watchDisplays(now ? "закрыли" : "открыли")
    onChange?(now)
  }

  private func watchDisplays(_ what: String) {
    flushEvents()   // прошлая крышка — что успели
    events.clear()
    events.start()
    eventsSince = nowNs()
    eventsWhat = what
    let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flushEvents() } }
    eventsDone = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: w)
  }

  private func flushEvents() {
    guard let w = eventsDone else { return }
    w.cancel()
    eventsDone = nil
    events.stop()
    AppLog.write(String(format: "крышку %@ — перестройки экранов за %.1f с: %@", eventsWhat,
                        Double(nowNs() - eventsSince) / 1e9, events.summary(since: eventsSince)))
  }

  /// Mac от сети (а не от батареи): на батарее «режима закрытой крышки» у macOS нет — через 2 с после закрытия она
  /// гасит все экраны, и наш тоже (docs/STREAM.md, «Вход с Малинки»).
  static var onAC: Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
    return (type as String) == kIOPMACPowerKey
  }
}

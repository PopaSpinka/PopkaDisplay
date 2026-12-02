// Крышка MacBook и сон нашего дисплея (docs/STREAM.md, «Крышка MacBook»). Крышку закрыли — macOS сама убирает
// экран MacBook и делает наш дисплей главным, но через 1,2 с усыпляет и его: программный дисплей она за монитор не
// считает, и «не гасить экран» (PreventUserIdleDisplaySleep) не помогает. Будит «пользователь что-то делает»
// (IOPMAssertionDeclareUserActivity) — за 0,1 с, дальше не засыпает (замер 24.11). Поэтому:
//  - наш дисплей уснул в первые 15 с после того, как закрыли крышку, — разбудить (позже — это уже сон от простоя,
//    как у любого монитора);
//  - движение мыши и нажатия клавиатуры Pi — тоже «пользователь что-то делает»: сбрасывают простой и будят экран,
//    как настоящие (события, посланные программой, macOS за действия человека не считает);
//  - наш дисплей появился, когда крышка уже была закрыта (экран Малинки включили щелчком её мыши), — macOS в «режим
//    закрытой крышки» не переходит: будит и встроенный экран и оставляет его главным, окна и окно входа — на нём,
//    невидимом (замер 24.11). Тогда встроенный — зеркалом нашего (видеоповтор, как в Системных настройках): всё — на
//    мониторе Малинки. Крышку открыли (или сеанс кончился) — зеркало снять; программа закрылась — macOS снимет сама.
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt

final class Waker: @unchecked Sendable {
  /// Событие для журнала.
  var onNote: ((String) -> Void)?
  /// Крышку закрыли или открыли (false), дисплей проснулся (true) — сейчас macOS может нарисовать тёмные кадры-вспышки,
  /// а после пробуждения — анимацию.
  var onTransition: ((Bool) -> Void)?
  private var displayID: CGDirectDisplayID = 0
  private let queue = DispatchQueue(label: "popkad.waker", qos: .utility)
  private var timer: DispatchSourceTimer?
  private let lock = NSLock()
  private var activityID: IOPMAssertionID = 0
  private var lastPoke: UInt64 = 0
  private var sleptAt: UInt64 = 0
  private var lid = false, lidClosedAt: UInt64 = 0
  /// Запись кадров идёт — каждое «пользователь что-то делает» в журнал (рывки по времени с ним сверить).
  var noteActivity = false
  private var mirrored: CGDirectDisplayID = 0   // встроенный экран, который мы сделали зеркалом нашего (0 — нет)
  /// Когда закрыли крышку (от программы; 0 — не знаем). Дисплей появился в первые секунды после этого — macOS ещё сама
  /// переходит в «режим закрытой крышки» (наш — главный, встроенный убран; замер 25.11: через 0,5–1,9 с после
  /// закрытия); зеркало, поставленное раньше, она потом сносит — лишняя перестройка, картинка прыгает. Поэтому
  /// зеркало — не раньше 2,5 с после закрытия. Ставит сеанс до start.
  var lidClosedHint: UInt64 = 0
  private static let macosLidGrace: UInt64 = 2_500_000_000

  /// Следить за нашим дисплеем 5 раз в секунду (чтение крышки и сна дисплея — микросекунды).
  func start(displayID id: CGDirectDisplayID) {
    lock.withLock { displayID = id }
    guard timer == nil else { return }   // уже следит (планшет повернули — дисплей тот же)
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: .milliseconds(200), leeway: .milliseconds(20))
    t.setEventHandler { [weak self] in self?.check() }
    timer = t
    t.resume()
  }

  func stop() {
    timer?.cancel(); timer = nil
    lock.withLock { displayID = 0 }
    queue.async { [self] in if mirrored != 0 { unmirror("сеанс кончился") } }
  }

  /// Мышь или клавиатура Pi в ходу. Экран спит — будить сразу; иначе — не чаще раза в секунду. Нашего дисплея нет
  /// (экран Малинки выключен, мышь работает) — смотреть главный экран Mac.
  func poke() {
    let now = nowNs()
    let id = lock.withLock { displayID != 0 ? displayID : CGMainDisplayID() }
    let asleep = CGDisplayIsAsleep(id) != 0
    let due = lock.withLock {
      guard now - lastPoke > UInt64(asleep ? 300 : 1000) * 1_000_000 else { return false }
      lastPoke = now
      return true
    }
    if due {
      declareActivity()
      if noteActivity { onNote?(asleep ? "мышь Pi: «пользователь что-то делает» (экран спал)" : "мышь Pi: «пользователь что-то делает»") }
    }
  }

  private func check() {
    let now = nowNs()
    let closed = Waker.lidClosed()
    if closed != lid { lid = closed; lidClosedAt = closed ? now : 0; onTransition?(false) }
    let id = lock.withLock { displayID }
    guard id != 0 else { return }
    clamshell(closed: closed, ours: id, now: now)
    let asleep = CGDisplayIsAsleep(id) != 0
    if !asleep {
      if sleptAt != 0 {
        onNote?(String(format: "второй монитор проснулся — через %.0f мс", Double(now - sleptAt) / 1e6))
        sleptAt = 0
        onTransition?(true)
      }
      return
    }
    guard closed, lidClosedAt != 0, now - lidClosedAt < 15_000_000_000 else { return }   // позже — сон от простоя
    if sleptAt == 0 {
      sleptAt = now
      onNote?(String(format: "крышку закрыли %.1f с назад, macOS усыпила второй монитор — бужу", Double(now - lidClosedAt) / 1e9))
    }
    declareActivity()
  }

  /// Крышка закрыта 2 с, наш дисплей работает, а встроенный macOS держит включённым — встроенный зеркалом нашего.
  /// Крышку открыли — зеркало снять.
  private func clamshell(closed: Bool, ours: CGDirectDisplayID, now: UInt64) {
    if !closed { if mirrored != 0 { unmirror("крышку открыли") }; return }
    guard mirrored == 0, now - lidClosedAt > 2_000_000_000, mirrorAllowed(now) else { return }
    _ = mirrorIfNeeded(ours: ours)
  }

  /// Крышка закрыта, наш работает, а главный — встроенный — встроенный зеркалом нашего. Главный, а не «включён»: от
  /// зарядки macOS будит встроенный и держит его главным, а на батарее (там «режима закрытой крышки» нет) встроенный
  /// спит — macOS считает его невключённым, — но главным остаётся, и окно входа и курсор — на нём, невидимом (было,
  /// 24.11: на Малинке обои, иногда и без курсора). true — зеркало есть или не нужно (встроенного нет в списке — macOS
  /// сама в «режиме закрытой крышки», главный — наш). Только на очереди queue.
  private func mirrorAllowed(_ now: UInt64) -> Bool {
    let h = lidClosedHint
    return h == 0 || h > now || now - h >= Waker.macosLidGrace
  }

  private func mirrorIfNeeded(ours: CGDirectDisplayID, allow: Bool = true) -> Bool {
    if mirrored != 0 { return true }
    guard CGDisplayIsActive(ours) != 0, CGDisplayIsAsleep(ours) == 0 else { return false }
    guard let builtin = Waker.builtinDisplay(), CGDisplayMirrorsDisplay(builtin) == 0, CGMainDisplayID() != ours else { return true }
    guard allow else { return false }   // крышку только что закрыли — ждать, macOS может сама
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return false }
    CGConfigureDisplayMirrorOfDisplay(c, builtin, ours)
    let r = CGCompleteDisplayConfiguration(c, .forAppOnly)   // программа закрылась — macOS вернёт как было
    if r == .success { mirrored = builtin }
    let how = CGDisplayIsActive(builtin) != 0 ? "включённым" : "спящим"
    onNote?(r == .success ? "крышка закрыта, а macOS держит встроенный экран главным (\(how)) — он теперь зеркало монитора Малинки"
                          : "крышка закрыта: сделать встроенный экран зеркалом не вышло (\(r.rawValue))")
    return r == .success
  }

  /// Сеанс начинается при закрытой крышке: разбудить экраны; macOS не сделала наш главным (крышку закрыли только что —
  /// ждать её до 2,5 с от закрытия) — сделать встроенный зеркалом нашего, а потом ждать, пока macOS успокоится. После зеркала она ещё 2–4 с перестраивает экраны (встроенный
  /// включается и гаснет снова, наш дисплей засыпает на доли секунды; захват срывается — замер 25.11), и картинка,
  /// пущенная сразу, на мониторе застывала и прыгала. Картинка — когда наш главный (или зеркало стоит), экраны не
  /// перестраивались и наш дисплей не спал 0,5 с подряд (не дольше 6 с от начала); до того на мониторе — обои с часами.
  /// 0,5 с, а не 1,2: после перехода следующее у macOS — сон нашего дисплея ровно через 2 с (будится за 0,2 с, тёмные
  /// кадры придерживаются), а ждать его — долго (пользователь 25.11: «наоборот заметно долго думает»).
  func settleClamshell(ours: CGDirectDisplayID) async {
    guard Waker.lidClosed() else { return }
    declareActivity()
    let t0 = nowNs()
    let watch = DisplayEvents()
    await MainActor.run { watch.start() }
    var mirrorReady = false, calmSince = t0, sleeps = 0, wasAsleep = false
    var done = false
    while nowNs() - t0 < 6_000_000_000 {
      try? await Task.sleep(nanoseconds: 100_000_000)
      let lastEvent = watch.last   // до часов: перестройка, пришедшая между ними, не уводит разность в минус (было: падение)
      let now = nowNs()
      if !mirrorReady {
        let allow = mirrorAllowed(now)
        let (ok, did) = queue.sync { () -> (Bool, Bool) in
          let before = mirrored
          return (mirrorIfNeeded(ours: ours, allow: allow), before == 0 && mirrored != 0)
        }
        mirrorReady = ok
        if did || !ok { calmSince = now }
        if !ok { continue }
      }
      let asleep = CGDisplayIsAsleep(ours) != 0 || CGDisplayIsActive(ours) == 0
      if asleep { calmSince = now; if !wasAsleep { sleeps += 1 } }   // будит check() (Waker), раз в 0,2 с
      wasAsleep = asleep
      calmSince = max(calmSince, lastEvent)
      if now >= calmSince && now - calmSince >= 500_000_000 { done = true; break }
    }
    let list = await MainActor.run { () -> String in watch.stop(); return watch.summary(since: t0) }
    let took = Double(nowNs() - t0) / 1e9
    onNote?(done ? String(format: "крышка закрыта: экраны успокоились за %.1f с (сон нашего дисплея %d; перестройки: %@) — картинка пошла", took, sleeps, list)
                 : String(format: "крышка закрыта: за %.1f с экраны не успокоились (сон %d; перестройки: %@) — картинка как есть", took, sleeps, list))
  }

  private func unmirror(_ why: String) {
    let builtin = mirrored
    mirrored = 0
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return }
    CGConfigureDisplayMirrorOfDisplay(c, builtin, kCGNullDirectDisplay)
    let r = CGCompleteDisplayConfiguration(c, .forAppOnly)
    onNote?(r == .success ? "\(why) — встроенный экран снова сам по себе" : "\(why): снять зеркало не вышло (\(r.rawValue))")
  }

  static func builtinDisplay() -> CGDirectDisplayID? {
    var n: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return nil }
    return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
  }

  private func declareActivity() {
    lock.lock(); var id = activityID; lock.unlock()
    IOPMAssertionDeclareUserActivity("PopkaDisplay: мышь, клавиатура Малинки или закрытая крышка" as CFString, kIOPMUserActiveLocal, &id)
    lock.lock(); activityID = id; lock.unlock()
  }

  /// Крышка закрыта (IOPMrootDomain, AppleClamshellState).
  static func lidClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    defer { IOObjectRelease(root) }
    guard root != 0 else { return false }
    return (IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? Bool) ?? false
  }
}

/// Перестройки экранов macOS (CGDisplayRegisterReconfigurationCallback) — когда была последняя и какие; для ожидания
/// «экраны успокоились» и журнала. start/stop — на главной очереди.
final class DisplayEvents: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [(t: UInt64, id: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags)] = []
  private var on = false
  /// Последняя перестройка (0 — не было).
  var last: UInt64 { lock.withLock { events.last?.t ?? 0 } }

  func start() {
    guard !on else { return }
    on = true
    CGDisplayRegisterReconfigurationCallback(DisplayEvents.callback, Unmanaged.passUnretained(self).toOpaque())
  }

  func stop() {
    guard on else { return }
    on = false
    CGDisplayRemoveReconfigurationCallback(DisplayEvents.callback, Unmanaged.passUnretained(self).toOpaque())
  }

  func clear() { lock.withLock { events = [] } }

  private static let callback: CGDisplayReconfigurationCallBack = { id, flags, info in
    guard let info, !flags.contains(.beginConfigurationFlag) else { return }
    let me = Unmanaged<DisplayEvents>.fromOpaque(info).takeUnretainedValue()
    me.lock.withLock { if me.events.count < 64 { me.events.append((nowNs(), id, flags)) } }
  }

  /// «+0,95 с встроенный: зеркало; +2,06 с 277: главный» — от t0, одинаковые подряд — одной записью.
  func summary(since t0: UInt64) -> String {
    let ev = lock.withLock { events }
    if ev.isEmpty { return "нет" }
    var out: [String] = [], prev = ""
    for e in ev {
      let what = (CGDisplayIsBuiltin(e.id) != 0 ? "встроенный" : "\(e.id)") + ": " + DisplayEvents.words(e.flags)
      if what != prev { out.append(String(format: "+%.2f с ", Double(Int64(e.t) - Int64(t0)) / 1e9) + what) }
      prev = what
    }
    return out.joined(separator: "; ")
  }

  static func words(_ f: CGDisplayChangeSummaryFlags) -> String {
    let names: [(CGDisplayChangeSummaryFlags, String)] = [
      (.addFlag, "добавлен"), (.removeFlag, "убран"), (.enabledFlag, "включён"), (.disabledFlag, "выключен"),
      (.movedFlag, "сдвинут"), (.setMainFlag, "главный"), (.setModeFlag, "режим"), (.mirrorFlag, "зеркало"),
      (.unMirrorFlag, "без зеркала"), (.desktopShapeChangedFlag, "форма стола")]
    let w = names.filter { f.contains($0.0) }.map(\.1)
    return w.isEmpty ? "перестройка" : w.joined(separator: ", ")
  }
}

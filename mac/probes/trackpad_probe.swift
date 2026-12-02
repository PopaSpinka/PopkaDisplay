// Пробник: трекпад и клавиатура MacBook — можно ли забрать их у macOS из программы в фоне (docs/RESEARCH.md, «Трекпад
// и клавиатура MacBook»). Шаги по Enter, у каждого — не дольше 6 с, Esc — раньше; в конце всё возвращается само
// (курсор снова ходит, перехват снят), и при Ctrl+C тоже.
//   swiftc -O trackpad_probe.swift -o /tmp/trackpad_probe && /tmp/trackpad_probe
//   1 «курсор стоит»: CGAssociateMouseAndMouseCursorPosition(false) — стоит ли курсор и идут ли сдвиги пальца
//   2 «щелчки и клавиши — мимо macOS»: перехват (CGEventTap, активный) — доходят ли до программ
//   3 прокрутка двумя пальцами — фазы, инерция, сдвиги в точках
//   4 ⌘Tab, ⌘Пробел, смахивание тремя пальцами — что перехват видит и что macOS делает всё равно
import AppKit
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
var swallow = false
var log: [String] = []
var counts: [String: Int] = [:]
var deltas = (x: 0.0, y: 0.0, n: 0)
var scrolls: [String] = []
var escPressed = false

func restore() { CGAssociateMouseAndMouseCursorPosition(1) }
signal(SIGINT) { _ in CGAssociateMouseAndMouseCursorPosition(1); exit(0) }

func name(_ t: CGEventType) -> String {
  switch t {
  case .mouseMoved: return "движение"
  case .leftMouseDown: return "левая нажата"
  case .leftMouseUp: return "левая отпущена"
  case .rightMouseDown: return "правая нажата"
  case .rightMouseUp: return "правая отпущена"
  case .leftMouseDragged: return "тащит"
  case .scrollWheel: return "прокрутка"
  case .keyDown: return "клавиша"
  case .keyUp: return "клавиша отпущена"
  case .flagsChanged: return "модификатор"
  case .tapDisabledByTimeout: return "ПЕРЕХВАТ ОТКЛЮЧЁН (долго)"
  case .tapDisabledByUserInput: return "ПЕРЕХВАТ ОТКЛЮЧЁН (ввод)"
  default: return "вид \(t.rawValue)"
  }
}

var tapRef: CFMachPort?
let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: CGEventMask.max,
                            callback: { _, type, e, _ in
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    counts[name(type), default: 0] += 1
    if let t = tapRef { CGEvent.tapEnable(tap: t, enable: true) }
    return Unmanaged.passUnretained(e)
  }
  let n = name(type)
  counts[n, default: 0] += 1
  if type == .mouseMoved || type == .leftMouseDragged {
    deltas.x += Double(e.getIntegerValueField(.mouseEventDeltaX)); deltas.y += Double(e.getIntegerValueField(.mouseEventDeltaY)); deltas.n += 1
  }
  if type == .scrollWheel, scrolls.count < 400 {
    let ph = e.getIntegerValueField(.scrollWheelEventScrollPhase), mo = e.getIntegerValueField(.scrollWheelEventMomentumPhase)
    let px = e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2), py = e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
    let cont = e.getIntegerValueField(.scrollWheelEventIsContinuous)
    scrolls.append("фаза \(ph) инерция \(mo) точки \(String(format: "%.1f, %.1f", px, py)) плавно \(cont)")
  }
  if type == .keyDown || type == .keyUp || type == .flagsChanged {
    let k = e.getIntegerValueField(.keyboardEventKeycode)
    if type == .keyDown, k == 53 { escPressed = true }   // Esc — шаг раньше
    if log.count < 60 { log.append("\(n) \(k) флаги \(String(e.flags.rawValue, radix: 16))") }
  } else if type != .mouseMoved && type != .leftMouseDragged && type != .scrollWheel && log.count < 60 {
    log.append(n)
  }
  if swallow && type != .mouseMoved && !(type == .keyDown && e.getIntegerValueField(.keyboardEventKeycode) == 53) { return nil }
  return Unmanaged.passUnretained(e)
}, userInfo: nil)
guard let tap else { print("перехват не создан — нет разрешения («Универсальный доступ» / «Мониторинг ввода»)"); exit(1) }
tapRef = tap
CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: false)

func step(_ title: String, _ what: String, seconds: Double = 6, dissociate: Bool = false, swallowAll: Bool = false) {
  print("\n── \(title)\n   \(what)\n   Enter — начать (идёт \(Int(seconds)) с, Esc — раньше)")
  _ = readLine()
  log = []; counts = [:]; deltas = (0, 0, 0); scrolls = []; escPressed = false
  let start = CGEvent(source: nil)!.location
  swallow = swallowAll
  if dissociate { CGAssociateMouseAndMouseCursorPosition(0) }
  CGEvent.tapEnable(tap: tap, enable: true)
  let t0 = Date()
  while Date().timeIntervalSince(t0) < seconds && !escPressed { CFRunLoopRunInMode(.defaultMode, 0.05, false) }
  CGEvent.tapEnable(tap: tap, enable: false)
  swallow = false
  restore()
  let end = CGEvent(source: nil)!.location
  tcflush(0, TCIFLUSH)   // что напечатали во время шага — мимо следующего Enter
  print("   итог: курсор \(Int(start.x)),\(Int(start.y)) → \(Int(end.x)),\(Int(end.y)); сдвиги пальца \(Int(deltas.x)),\(Int(deltas.y)) в \(deltas.n) событиях")
  print("   события: " + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
  if !log.isEmpty { print("   по порядку: " + log.prefix(40).joined(separator: " · ")) }
  if !scrolls.isEmpty {
    let s = scrolls
    print("   прокрутка (\(s.count)): " + (s.prefix(6) + ["…"] + s.suffix(6)).joined(separator: " | "))
  }
}

print("Проба трекпада и клавиатуры MacBook. Всё вернётся само после каждого шага.")
step("1. Курсор стоит", "Водите пальцем по трекпаду. Курсор должен стоять на месте.", dissociate: true)
step("2. Щелчки и клавиши — мимо macOS", "Щёлкните пару раз и напечатайте несколько букв — до программ они дойти не должны.", swallowAll: true)
step("3. Прокрутка", "Прокрутите двумя пальцами и резко отпустите (с инерцией).", seconds: 5)
step("4. Системные", "Нажмите ⌘Tab, ⌘Пробел, смахните тремя пальцами вверх. Скажите, что macOS сделала.", swallowAll: true)
restore()
print("\nГотово. Курсор и клавиатура — как были.")

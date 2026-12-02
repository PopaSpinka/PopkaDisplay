// Клавиатура, подключённая к Pi, печатает на Mac (docs/STREAM.md, «Клавиатура Малинки»). Pi шлёт код клавиши
// Linux и «нажата / отпущена / повтор»; здесь — код клавиши Mac (виртуальный, как у клавиатуры Apple), модификаторы
// (Shift, Ctrl, Alt → ⌥, Win → ⌘ — как macOS назначает клавиатурам ПК; у Magic Keyboard они и так на своих местах),
// мультимедийные клавиши (громкость, пауза, яркость) — системными событиями, как у клавиатуры Mac. Буквы — в
// текущей раскладке Mac: событие несёт клавишу, не букву. Клавиатура ПК по настройке (pcSwap) — Alt как ⌘, Win как ⌥:
// ⌘ рядом с пробелом, как у Mac; клавиатуры Apple (Pi помечает их) не трогаются. Нажатые модификаторы ставятся и на
// события мыши Pi (⌘-щелчок). Связь пропала — всё зажатое отпускается (releaseAll).
import AppKit
import CoreGraphics

final class PiKeyboard: @unchecked Sendable {
  struct Msg { var seq: UInt32; var code: Int; var value: Int; var apple: Bool; var tPi: UInt64 }

  private let queue = DispatchQueue(label: "popkad.keys", qos: .userInteractive)
  private let src = CGEventSource(stateID: .hidSystemState)
  private var lastSeq: UInt32 = 0, haveSeq = false
  private var down: Set<Int> = []          // зажатые клавиши (коды Linux, после замены)
  private var pressedAs: [Int: Int] = [:]  // клавиша → как её нажали (настройку сменили, пока зажата, — отпустить ту же)
  private var s = PiInputSettings()
  private var capsOn = false
  private let lock = NSLock()
  private var flagsNow: CGEventFlags = []
  private var lags: [Double] = []
  private var count = 0

  /// Модификаторы, зажатые на клавиатуре Pi, — для событий мыши Pi.
  var flags: CGEventFlags { lock.lock(); defer { lock.unlock() }; return flagsNow }

  /// Новые настройки — со следующей клавиши; выключили — отпустить зажатое.
  func apply(_ n: PiInputSettings) {
    queue.async { [self] in
      s = n
      if !n.enabled { releaseNow() }
    }
  }

  func handle(_ m: Msg, macNs: UInt64?) {
    queue.async { [self] in
      if haveSeq && Int32(bitPattern: m.seq &- lastSeq) <= 0 { return }   // повтор или старый
      lastSeq = m.seq; haveSeq = true
      guard s.enabled else { return }
      let code: Int
      if m.value == 1 {
        code = s.pcSwap && !m.apple ? PiKeyboard.pcSwap[m.code] ?? m.code : m.code
        pressedAs[m.code] = code
      } else {
        code = pressedAs[m.code] ?? m.code
        if m.value == 0 { pressedAs[m.code] = nil }
      }
      key(code, m.value)
      let now = nowNs()
      lock.lock()
      count += 1
      if let t = macNs, now > t { lags.append(Double(now - t) / 1e6) }
      lock.unlock()
    }
  }

  /// За прошедшую секунду: сколько событий и медиана «событие на Pi → событие macOS».
  func live() -> (events: Int, lagMs: Double?) {
    lock.lock(); defer { count = 0; lags.removeAll(); lock.unlock() }
    let s = lags.sorted()
    return (count, s.isEmpty ? nil : s[s.count / 2])
  }

  /// Отпустить всё зажатое (связь пропала, сеанс кончился): иначе клавиша осталась бы нажатой.
  func releaseAll() { queue.async { [self] in releaseNow() } }

  private func releaseNow() {
    for c in down { key(c, 0) }
    down.removeAll()
    pressedAs.removeAll()
  }

  // MARK: клавиши

  private func key(_ code: Int, _ value: Int) {
    if let media = PiKeyboard.media[code] {   // мультимедийные: системным событием, повторов не нужно
      if value != 2 { postMedia(media, down: value == 1) }
      return
    }
    guard let vk = PiKeyboard.keymap[code] else { return }
    if value == 1 { down.insert(code) } else if value == 0 { down.remove(code) }
    if let mod = PiKeyboard.modifiers[code] {
      if value == 2 { return }
      if code == 58 {   // Caps Lock: переключает при нажатии
        if value == 1 { capsOn.toggle() }
      }
      let f = currentFlags()
      lock.lock(); flagsNow = f; lock.unlock()
      _ = mod
      guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: value == 1) else { return }
      e.type = .flagsChanged
      e.flags = f
      e.post(tap: .cghidEventTap)
      return
    }
    guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: value != 0) else { return }
    e.flags = currentFlags()
    if value == 2 { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    e.post(tap: .cghidEventTap)
  }

  /// Флаги из зажатых модификаторов (общие и «левый/правый», как у настоящей клавиатуры).
  private func currentFlags() -> CGEventFlags {
    var f: UInt64 = 0x100   // «не сливать» — так помечены события настоящих клавиатур
    for c in down { if let m = PiKeyboard.modifiers[c] { f |= m } }
    if capsOn { f |= CGEventFlags.maskAlphaShift.rawValue }
    return CGEventFlags(rawValue: f)
  }

  /// Запереть Mac — как ⌃⌘Q с клавиатуры (замочек Малинки, docs/PHONE.md, «Замочек»): Q с ⌃ и ⌘, нажата и отпущена.
  static func lockScreen() {
    let src = CGEventSource(stateID: .hidSystemState)
    let f = CGEventFlags(rawValue: 0x100 | modifiers[29]! | modifiers[125]!)   // левые ⌃ и ⌘, как с клавиатуры
    for down in [true, false] {
      guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0x0C, keyDown: down) else { continue }
      e.flags = f
      e.post(tap: .cghidEventTap)
    }
  }

  private func postMedia(_ type: Int32, down: Bool) {
    let data1 = Int((type << 16) | ((down ? 0xA : 0xB) << 8))
    let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: 0xA00),
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
    e?.cgEvent?.post(tap: .cghidEventTap)
  }

  // MARK: таблицы — коды Linux (input-event-codes.h) → клавиши Mac (Carbon, kVK_*)

  static let keymap: [Int: CGKeyCode] = [
    1: 0x35, 2: 0x12, 3: 0x13, 4: 0x14, 5: 0x15, 6: 0x17, 7: 0x16, 8: 0x1A, 9: 0x1C, 10: 0x19, 11: 0x1D,
    12: 0x1B, 13: 0x18, 14: 0x33, 15: 0x30,
    16: 0x0C, 17: 0x0D, 18: 0x0E, 19: 0x0F, 20: 0x11, 21: 0x10, 22: 0x20, 23: 0x22, 24: 0x1F, 25: 0x23,
    26: 0x21, 27: 0x1E, 28: 0x24, 29: 0x3B,
    30: 0x00, 31: 0x01, 32: 0x02, 33: 0x03, 34: 0x05, 35: 0x04, 36: 0x26, 37: 0x28, 38: 0x25,
    39: 0x29, 40: 0x27, 41: 0x32, 42: 0x38, 43: 0x2A,
    44: 0x06, 45: 0x07, 46: 0x08, 47: 0x09, 48: 0x0B, 49: 0x2D, 50: 0x2E,
    51: 0x2B, 52: 0x2F, 53: 0x2C, 54: 0x3C, 55: 0x43, 56: 0x3A, 57: 0x31, 58: 0x39,
    59: 0x7A, 60: 0x78, 61: 0x63, 62: 0x76, 63: 0x60, 64: 0x61, 65: 0x62, 66: 0x64, 67: 0x65, 68: 0x6D,
    69: 0x47, 71: 0x59, 72: 0x5B, 73: 0x5C, 74: 0x4E, 75: 0x56, 76: 0x57, 77: 0x58, 78: 0x45,
    79: 0x53, 80: 0x54, 81: 0x55, 82: 0x52, 83: 0x41, 86: 0x0A, 87: 0x67, 88: 0x6F,
    96: 0x4C, 97: 0x3E, 98: 0x4B, 99: 0x69, 100: 0x3D,
    102: 0x73, 103: 0x7E, 104: 0x74, 105: 0x7B, 106: 0x7C, 107: 0x77, 108: 0x7D, 109: 0x79, 110: 0x72, 111: 0x75,
    117: 0x51, 119: 0x71, 125: 0x37, 126: 0x36,
    183: 0x69, 184: 0x6B, 185: 0x71, 186: 0x6A, 187: 0x40, 188: 0x4F, 189: 0x50, 190: 0x5A,
  ]

  /// Модификаторы: общий флаг и флаг стороны (как у событий настоящей клавиатуры Mac). Caps Lock — отдельно.
  static let modifiers: [Int: UInt64] = [
    42: CGEventFlags.maskShift.rawValue | 0x02, 54: CGEventFlags.maskShift.rawValue | 0x04,
    29: CGEventFlags.maskControl.rawValue | 0x01, 97: CGEventFlags.maskControl.rawValue | 0x2000,
    56: CGEventFlags.maskAlternate.rawValue | 0x20, 100: CGEventFlags.maskAlternate.rawValue | 0x40,
    125: CGEventFlags.maskCommand.rawValue | 0x08, 126: CGEventFlags.maskCommand.rawValue | 0x10,
    58: 0,
  ]

  /// Клавиатура ПК как у Mac: левые и правые Alt и Win местами (Alt — у пробела, где у Mac ⌘).
  static let pcSwap: [Int: Int] = [56: 125, 125: 56, 100: 126, 126: 100]

  /// Мультимедийные (коды Linux → NX_KEYTYPE_*): громкость, без звука, пауза, вперёд/назад, яркость.
  static let media: [Int: Int32] = [
    115: 0, 114: 1, 113: 7, 164: 16, 163: 17, 165: 18, 225: 2, 224: 3,
  ]
}

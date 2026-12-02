// Мышь и клавиатура Pi: что подключено (Pi сообщает сам, InputDevs) и настройки (окно настроек → «Мышь и
// клавиатура»; docs/STREAM.md, «Мышь Малинки»). Свои, не Mac: настройки мыши самого Mac на синтетические события не
// действуют, а направление прокрутки у Mac одно на мышь и трекпад.
import Foundation

struct PiInputDevice: Equatable {
  enum Kind: UInt8 { case mouse = 1, keyboard, media }
  var kind: Kind
  var bus: Int        // 3 — USB, 5 — Bluetooth
  var vendor: Int
  var name: String
  var apple: Bool { vendor == 0x05AC || vendor == 0x004C }   // Apple: по USB и по Bluetooth
}

/// Ползунки — от 0 до 1; по умолчанию — как было задумано до настроек (середина скорости, строка на щелчок колеса).
struct PiInputSettings: Codable, Equatable {
  var enabled = true          // мышь и клавиатура Pi управляют Mac
  var speed = 0.5             // скорость курсора
  var acceleration = true     // разгон: медленно — точно, быстро — далеко
  var primaryRight = false    // основная кнопка — правая (для левши)
  var sideBack = true         // боковые кнопки — «Назад» и «Вперёд» (⌘[ и ⌘]); false — как есть, кнопки 4 и 5
  var scrollSpeed = 0.35
  var natural = true          // направление колеса: естественное (как трекпад) или как в Windows
  var smooth = false          // плавная прокрутка: точками, с замедлением, а не строками
  var pcSwap = false          // клавиатура ПК: Alt — ⌘, Win — ⌥ (клавиатуры Apple не трогаются)

  /// Множитель скорости курсора: 0,41…2,46, середина — 1.
  var speedFactor: Double { pow(2, (speed - 0.5) * 2.6) }
  /// Строк на щелчок колеса: 0,38…6,1; по умолчанию — 1.
  var linesPerNotch: Double { pow(2, (scrollSpeed - 0.35) * 4) }
  /// Естественная прокрутка в настройках Mac (одна на мышь и трекпад) — с неё начинается своя у мыши Pi.
  static var systemNatural: Bool {
    UserDefaults(suiteName: ".GlobalPreferences")?.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
  }
}

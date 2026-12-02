// Что показывает наш дисплей и как его точки ложатся в кадр (docs/STREAM.md, «Видеоповтор»). Обычно — свой стол во
// весь кадр. Видеоповтор macOS («Дисплеи → Использовать как → Видеоповтор для …»): наш дисплей — копия другого экрана,
// а захват macOS копий не видит (было 24.11: «захват не видит дисплей», сеанс планшета падал и вставал по кругу) —
// снимаем тот экран и вписываем в кадр с полосами (пропорции разные: MacBook 3024×1964, монитор 16:9, планшет 16:10).
// Курсор, касания планшета и мышь Малинки — через ту же карту.
import CoreGraphics

struct ScreenMap: Equatable {
  let own: CGDirectDisplayID      // наш дисплей
  let source: CGDirectDisplayID   // чей стол в кадре: наш или тот, который он повторяет
  let bounds: CGRect              // место этого стола у macOS, точки
  let content: CGRect             // где он в кадре, пиксели (без полос)

  var mirrored: Bool { source != own }
  /// Пикселей кадра в точке стола.
  var scale: Double { content.width / max(bounds.width, 1) }

  /// Карта дисплея для кадра width×height; nil — дисплея нет.
  static func of(_ id: CGDirectDisplayID, width: Int, height: Int) -> ScreenMap? {
    let m = CGDisplayMirrorsDisplay(id)
    let src = m != kCGNullDirectDisplay ? m : id
    let b = CGDisplayBounds(src)
    guard b.width > 0, b.height > 0, width > 0, height > 0 else { return nil }
    let w = Double(width), h = Double(height)
    let s = min(w / b.width, h / b.height)
    // чётные края — у NV12 цвет на пару пикселей
    func even(_ v: Double) -> Double { (v / 2).rounded() * 2 }
    let cw = min(w, even(b.width * s)), ch = min(h, even(b.height * s))
    return ScreenMap(own: id, source: src, bounds: b,
                     content: CGRect(x: even((w - cw) / 2), y: even((h - ch) / 2), width: cw, height: ch))
  }

  /// Точка стола macOS → пиксель кадра.
  func toFrame(_ p: CGPoint) -> CGPoint {
    CGPoint(x: content.minX + (p.x - bounds.minX) * scale, y: content.minY + (p.y - bounds.minY) * scale)
  }
  /// Пиксель кадра → точка стола macOS (в полосах — на краю стола).
  func toPoint(_ px: CGPoint) -> CGPoint {
    let x = min(max(px.x, content.minX), content.maxX - 1), y = min(max(px.y, content.minY), content.maxY - 1)
    return CGPoint(x: bounds.minX + (x - content.minX) / scale, y: bounds.minY + (y - content.minY) / scale)
  }
}

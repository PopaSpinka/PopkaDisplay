// Значок PopkaDisplay: монитор на ножке (рисуется сам, шаблоном — цвет даёт строка меню).
import AppKit
import SwiftUI

enum IconKind { case off, connecting, on, attention }

enum MenuIcon {
  /// 18×14 точек, шаблон: macOS сама красит под светлую или тёмную строку меню. Монитор на ножке: выключен — бледный
  /// контур, работает — залит, подключается — три точки, нужно внимание — залит и точка в углу.
  static func image(_ kind: IconKind) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 14), flipped: true) { _ in
      let ink = NSColor.black.withAlphaComponent(kind == .off ? 0.5 : 1)
      let mon = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 15, height: 9), xRadius: 2, yRadius: 2)
      mon.lineWidth = 1.5
      if kind == .on || kind == .attention { ink.withAlphaComponent(0.9).setFill(); mon.fill() }
      ink.setStroke()
      mon.stroke()
      let stand = NSBezierPath()
      stand.move(to: NSPoint(x: 9, y: 10.5)); stand.line(to: NSPoint(x: 9, y: 13))
      stand.move(to: NSPoint(x: 6.5, y: 13)); stand.line(to: NSPoint(x: 11.5, y: 13))
      stand.lineWidth = 1.5; stand.lineCapStyle = .round
      stand.stroke()
      if kind == .connecting {
        ink.setFill()
        for x in [5.5, 8.25, 11.0] { NSBezierPath(ovalIn: NSRect(x: x, y: 5.1, width: 1.6, height: 1.6)).fill() }
      }
      if kind == .attention {   // точка в углу — «вырез» в заливке, чтобы читалась
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: NSRect(x: 11.2, y: 0, width: 7, height: 7)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSColor.black.setFill()
        NSBezierPath(ovalIn: NSRect(x: 12.4, y: 1.2, width: 4.6, height: 4.6)).fill()
      }
      return true
    }
    img.isTemplate = true
    return img
  }
}

/// Значок программы в окнах: синий квадрат со скруглением, белый монитор.
struct AppGlyph: View {
  var size: CGFloat = 30
  var body: some View {
    RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
      .fill(Color(red: 0.04, green: 0.52, blue: 1.0))
      .frame(width: size, height: size)
      .overlay(Image(nsImage: MenuIcon.image(.on)).renderingMode(.template).foregroundStyle(.white)
        .scaleEffect(size / 30))
  }
}

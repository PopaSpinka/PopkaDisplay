// Касания планшета → мышь Mac (docs/TABLET.md, «Касания»). Жесты разбирает планшет (Touch.java) и шлёт готовое:
// нажать, тащить, отпустить, щелчок, правый щелчок, прокрутка — с местом в пикселях кадра. Здесь — события macOS в
// этом месте дисплея планшета: курсор Mac встаёт под палец. Двойной щелчок — второе нажатие быстро и рядом с прошлым.
// Нужно разрешение «Универсальный доступ» — то же, что для мыши Малинки.
import AppKit
import CoreGraphics

final class TabletTouch: @unchecked Sendable {
  enum Kind: UInt8 { case down = 2, drag, up, click, right, scroll }
  struct Msg {
    let seq: UInt32
    let kind: Kind
    let phase: UInt8          // прокрутка: 1 — начало, 2 — идёт, 4 — конец (как у трекпада)
    let x, y, dx, dy: Int     // пиксели кадра; dx, dy — ход пальцев для прокрутки
  }

  /// Дисплей планшета: как пиксели кадра ложатся на стол macOS (видеоповтор — на повторяемый экран, ScreenMap).
  var geometry: () -> ScreenMap? = { nil }
  var onNeedPermission: (() -> Void)?
  /// Жест целиком — строкой в журнал (щелчок, хват, прокрутка), не каждое движение.
  var onNote: ((String) -> Void)?
  private var scrollSteps = 0, scrollSum = (x: 0.0, y: 0.0), dragSteps = 0
  private let src = CGEventSource(stateID: .hidSystemState)
  private let queue = DispatchQueue(label: "popka.touch", qos: .userInteractive)
  private var lastSeq: UInt32?
  private var lastDown: (t: UInt64, p: CGPoint, n: Int)?
  private var pressed = false

  /// Из потока приёма связи; повторы (тем же номером) и старое — мимо.
  func handle(_ m: Msg) {
    queue.async { [self] in
      if let l = lastSeq, Int32(bitPattern: m.seq &- l) <= 0 { return }
      lastSeq = m.seq
      guard PiMouse.allowed else { onNeedPermission?(); return }
      guard let g = geometry() else { return }
      let p = g.toPoint(CGPoint(x: m.x, y: m.y))
      let pt = String(format: "%.0f, %.0f", p.x, p.y)
      switch m.kind {
      case .down: button(.leftMouseDown, .left, p); pressed = true; dragSteps = 0
      case .drag: post(pressed ? .leftMouseDragged : .mouseMoved, .left, p, clicks: lastDown?.n ?? 1); dragSteps += 1
      case .up: button(.leftMouseUp, .left, p); pressed = false; onNote?("касание: хват, \(dragSteps) шагов, отпущен в \(pt)")
      case .click:
        button(.leftMouseDown, .left, p); button(.leftMouseUp, .left, p)
        onNote?("касание: щелчок\((lastDown?.n ?? 1) > 1 ? " (\(lastDown!.n)-й подряд)" : "") в \(pt)")
      case .right: button(.rightMouseDown, .right, p); button(.rightMouseUp, .right, p); onNote?("касание: правый щелчок в \(pt)")
      case .scroll:
        let dx = Double(m.dx) / g.scale, dy = Double(m.dy) / g.scale
        if m.phase == 1 { scrollSteps = 0; scrollSum = (0, 0) }
        scrollSteps += 1; scrollSum.x += dx; scrollSum.y += dy
        scroll(dx, dy, phase: m.phase, at: p)
        if m.phase == 4 { onNote?(String(format: "касание: прокрутка, %d шагов, ход %.0f, %.0f точек", scrollSteps, scrollSum.x, scrollSum.y)) }
      }
    }
  }

  /// Планшет начал счёт касаний заново (приложение перезапустилось): прежний номер не в счёт.
  func restart() { queue.async { [self] in lastSeq = nil } }

  /// Отпустить кнопку, если зажата (связь оборвалась посреди хвата).
  func releaseAll() {
    queue.async { [self] in
      guard pressed, let at = CGEvent(source: nil)?.location else { return }
      button(.leftMouseUp, .left, at); pressed = false
    }
  }

  private func button(_ type: CGEventType, _ b: CGMouseButton, _ p: CGPoint) {
    var clicks = 1
    if type == .leftMouseDown {
      let t = nowNs()
      if let d = lastDown, Double(t - d.t) / 1e9 < NSEvent.doubleClickInterval, hypot(p.x - d.p.x, p.y - d.p.y) < 12 { clicks = d.n + 1 }
      lastDown = (t, p, clicks)
    } else if type == .leftMouseUp {
      clicks = lastDown?.n ?? 1
    }
    post(type, b, p, clicks: clicks)
  }

  private func post(_ type: CGEventType, _ b: CGMouseButton, _ p: CGPoint, clicks: Int) {
    guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: b) else { return }
    e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
    e.post(tap: .cghidEventTap)
  }

  /// Прокрутка за пальцами, точками, с фазами трекпада (начало, ход, конец) — программы листают плавно.
  /// Палец вниз — страница вниз за ним (положительный ход по колесу — содержимое едет вниз).
  private func scroll(_ dx: Double, _ dy: Double, phase: UInt8, at p: CGPoint) {
    if phase == 1, let m = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
      m.post(tap: .cghidEventTap)   // листать то, что под пальцами
    }
    guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                          wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
    e.location = p   // под пальцами (событие иначе берёт место курсора на миг создания)
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
    e.post(tap: .cghidEventTap)
  }
}

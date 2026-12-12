// Виртуальный дисплей под экран приёмника: его пиксели, его точная частота, его физический размер.
// Pi, Retina: «как 3/4 ширины» в точках (2560×1440 → 1920×1080), рисуется вдвое — захват ужимает до пикселей монитора.
// Планшет: стол — points точек в ширину (1280 — «как 1280×800» Retina, точка в точку; 1440, 1600 — рисуется вдвое,
// захват ужимает до 2560×1600; ширина экрана — 1:1, без Retina). Номер дисплея свой (serial): у Pi и планшета разные —
// macOS помнит по нему, где стоит каждый.
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

final class VirtualScreen {
  let display: CGVirtualDisplay
  var id: CGDirectDisplayID { display.displayID }
  private static let vendorID: UInt32 = 0x504B   // «PK»
  private let serial: UInt32
  private var tabletMode: TabletMode?
  private var claimedID: CGDirectDisplayID?
  /// Номера дисплеев, занятых сеансами этой программы (Pi и планшет).
  private static var taken = Set<CGDirectDisplayID>()
  private static let takenLock = NSLock()

  private struct TabletMode {
    let width: Int
    let height: Int
    let scale: Int
    let refreshRate: Double

    func matches(_ mode: CGDisplayMode) -> Bool {
      mode.width == width && mode.height == height && mode.pixelWidth == width * scale &&
        mode.pixelHeight == height * scale && abs(mode.refreshRate - refreshRate) < 0.01
    }
  }

  /// macOS иногда выбирает режим без HiDPI даже с теми же размерами в пикселях. Ширина в точках не определяет, чей это дисплей.
  @MainActor func prepareForCapture(_ id: CGDirectDisplayID) throws -> Bool {
    guard id == self.id, CGDisplayIsOnline(id) != 0, CGDisplayVendorNumber(id) == Self.vendorID,
          CGDisplayModelNumber(id) == serial, CGDisplaySerialNumber(id) == serial else {
      throw NSError(domain: "popkad", code: 4, userInfo: [NSLocalizedDescriptionKey:
        L("display \(id) does not match the virtual display", "дисплей \(id) не соответствует созданному виртуальному дисплею")])
    }
    let available = Self.takenLock.withLock {
      if claimedID == id { return true }
      guard Self.taken.insert(id).inserted else { return false }
      if let claimedID { Self.taken.remove(claimedID) }
      claimedID = id
      return true
    }
    guard available else {
      throw NSError(domain: "popkad", code: 4, userInfo: [NSLocalizedDescriptionKey:
        L("display \(id) is used by another session", "дисплей \(id) уже у другого сеанса")])
    }
    if let tabletMode, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay,
       CGDisplayCopyDisplayMode(id).map(tabletMode.matches) != true {
      let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
      let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
      // Если нужный режим недоступен, захват и ввод используют фактические границы этого же дисплея.
      if let requested = modes.first(where: { $0.isUsableForDesktopGUI() && tabletMode.matches($0) }) {
        return CGDisplaySetDisplayMode(id, requested, nil) == .success
      }
    }
    return false
  }

  deinit {
    if let claimedID {
      Self.takenLock.withLock { _ = Self.taken.remove(claimedID) }
    }
  }

  /// Ширина стола планшета в точках — выбор в настройках (docs/TABLET.md).
  static let tabletPoints = [1280, 1440, 1600, 2560]

  init?(mode m: PiMode, retina: Bool, points: Int? = nil, serial: UInt32 = 1) {
    let d = CGVirtualDisplayDescriptor()
    d.name = m.name.isEmpty ? "PopkaDisplay" : "PopkaDisplay — \(m.name)"
    d.vendorID = Self.vendorID
    d.productID = serial
    d.serialNum = serial
    // точки стола и пиксели, в которых macOS его рисует (Retina — вдвое)
    // планшет: points — длинная сторона стола (как 1280×800; повёрнут в портрет — как 800×1280)
    let portrait = m.height > m.width
    let ptsW = points.map { portrait ? $0 * m.width / m.height : $0 } ?? (retina ? m.width * 3 / 4 : m.width)
    let ptsH = points.map { portrait ? $0 : $0 * m.height / m.width } ?? (retina ? m.height * 3 / 4 : m.height)
    let hiDPI = ptsW < m.width
    let pw = hiDPI ? ptsW * 2 : m.width, ph = hiDPI ? ptsH * 2 : m.height
    // планшет можно повернуть (reconfigure): наибольшие размеры — на оба положения
    let side = max(pw, ph, m.width, m.height, ptsW, ptsH)
    d.maxPixelsWide = UInt32(points != nil ? side : max(pw, m.width))
    d.maxPixelsHigh = UInt32(points != nil ? side : max(ph, m.height))
    d.sizeInMillimeters = m.mmW > 0 ? CGSize(width: m.mmW, height: m.mmH) : CGSize(width: 597, height: 336)
    d.queue = DispatchQueue(label: "popkad.display")
    // Дисплей прошлого запуска, чей процесс умер, macOS не убирает, пока спит встроенный экран, — и новый с тем же
    // серийным номером (по нему macOS помнит, где стоит монитор) не создаётся. Тогда — «пользователь здесь»
    // (экран Mac просыпается, старый дисплей уходит) и ещё раз (docs/STREAM.md, «Зависший дисплей»).
    var made = CGVirtualDisplay(descriptor: d)
    for _ in 0..<20 where made == nil {
      var id: IOPMAssertionID = 0
      IOPMAssertionDeclareUserActivity("PopkaDisplay: старый виртуальный дисплей" as CFString, kIOPMUserActiveLocal, &id)
      Thread.sleep(forTimeInterval: 0.25)
      made = CGVirtualDisplay(descriptor: d)
    }
    guard let vd = made else { return nil }
    let (s, tabletMode) = VirtualScreen.settings(mode: m, retina: retina, points: points)
    guard vd.apply(s) else { return nil }
    display = vd
    self.serial = serial
    self.tabletMode = tabletMode
  }

  /// Тот же дисплей — новый режим (планшет повернули альбом ↔ портрет): номер дисплея и окна на нём остаются.
  /// Пересоздавать дисплей нельзя: захват macOS после быстрой смены дисплеев снимал чужой — дисплей Малинки (24.11).
  func reconfigure(mode m: PiMode, retina: Bool, points: Int?) -> Bool {
    let (s, tabletMode) = VirtualScreen.settings(mode: m, retina: retina, points: points)
    guard display.apply(s) else { return false }
    self.tabletMode = tabletMode
    return true
  }

  /// Режимы дисплея под экран приёмника и запрошенный масштаб планшета.
  private static func settings(mode m: PiMode, retina: Bool, points: Int?) -> (CGVirtualDisplaySettings, TabletMode?) {
    // планшет: points — длинная сторона стола (как 1280×800; повёрнут в портрет — как 800×1280)
    let portrait = m.height > m.width
    let ptsW = points.map { portrait ? $0 * m.width / m.height : $0 } ?? (retina ? m.width * 3 / 4 : m.width)
    let ptsH = points.map { portrait ? $0 : $0 * m.height / m.width } ?? (retina ? m.height * 3 / 4 : m.height)
    let hiDPI = ptsW < m.width
    let s = CGVirtualDisplaySettings()
    s.hiDPI = hiDPI ? 1 : 0
    let chosen = CGVirtualDisplayMode(width: UInt32(ptsW), height: UInt32(ptsH), refreshRate: m.refreshHz)
    if points != nil {   // планшет: выбранный — первым, остальные — тоже в «Настройках → Дисплеи»
      let long = max(m.width, m.height)
      s.modes = [chosen] + VirtualScreen.tabletPoints.filter { $0 != max(ptsW, ptsH) && $0 <= long }.map {
        portrait ? CGVirtualDisplayMode(width: UInt32($0 * m.width / m.height), height: UInt32($0), refreshRate: m.refreshHz)
                 : CGVirtualDisplayMode(width: UInt32($0), height: UInt32($0 * m.height / m.width), refreshRate: m.refreshHz)
      }
    } else {
      let full = CGVirtualDisplayMode(width: UInt32(m.width), height: UInt32(m.height), refreshRate: m.refreshHz)
      let three = CGVirtualDisplayMode(width: UInt32(m.width * 3 / 4), height: UInt32(m.height * 3 / 4), refreshRate: m.refreshHz)
      s.modes = retina ? [three, full] : [full, three]
    }
    return (s, points.map { _ in TabletMode(width: ptsW, height: ptsH, scale: hiDPI ? 2 : 1, refreshRate: m.refreshHz) })
  }
}

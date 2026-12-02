// Наш дисплей появился — macOS может сменить разрешение других экранов: настройки она помнит отдельно для каждого
// набора подключённых дисплеев (25.11: с дисплеем планшета у встроенного экрана было 1512×982, без него — 1352×878 —
// включили планшет, и весь экран MacBook перестраивался, панель в строке меню прыгала). Перед созданием дисплея
// запомнить режимы остальных экранов, после — вернуть сменившиеся и записать их в macOS для этого набора (permanently),
// чтобы в следующий раз она не меняла. Видеоповтор — не трогать: там режим меняется нарочно.
import CoreGraphics
import Foundation

struct ModeKeeper {
  private struct Mode { let id: Int32; let w, h, pw, ph: Int }
  private let before: [CGDirectDisplayID: Mode]

  /// Режимы всех экранов сейчас (наших ещё нет).
  init() {
    var b: [CGDirectDisplayID: Mode] = [:]
    for id in ModeKeeper.active() { if let m = CGDisplayCopyDisplayMode(id) { b[id] = ModeKeeper.mode(m) } }
    before = b
  }

  /// Через 0,6 и 1,5 с после появления нашего дисплея (macOS перестраивает экраны не сразу) — сменившиеся вернуть.
  func keep(ours: CGDirectDisplayID, log: @escaping (String) -> Void) {
    for d in [0.6, 1.5] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.restore(ours: ours, log: log) } }
  }

  private func restore(ours: CGDirectDisplayID, log: (String) -> Void) {
    let ids = ModeKeeper.active()
    if ids.contains(where: { CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay || CGDisplayIsInMirrorSet($0) != 0 }) { return }
    var fixes: [(CGDirectDisplayID, CGDisplayMode, Mode, Mode)] = []
    for id in ids where id != ours {
      guard let was = before[id], let now = CGDisplayCopyDisplayMode(id) else { continue }
      let n = ModeKeeper.mode(now)
      if n.w == was.w && n.h == was.h && n.pw == was.pw && n.ph == was.ph { continue }
      let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
      let all = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
      if let m = all.first(where: { $0.ioDisplayModeID == was.id && $0.width == was.w && $0.height == was.h })
        ?? all.first(where: { $0.width == was.w && $0.height == was.h && $0.pixelWidth == was.pw && $0.pixelHeight == was.ph }) {
        fixes.append((id, m, was, n))
      }
    }
    guard !fixes.isEmpty else { return }
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return }
    for (id, m, _, _) in fixes { CGConfigureDisplayWithDisplayMode(cfg, id, m, nil) }
    let r = CGCompleteDisplayConfiguration(cfg, .permanently)
    for (id, _, was, n) in fixes {
      log("экран \(id): macOS сменила разрешение на \(n.w)×\(n.h), когда появился наш дисплей — вернул \(was.w)×\(was.h)" +
          (r == .success ? " и запомнил для этого набора экранов" : " — не вышло (\(r.rawValue))"))
    }
  }

  private static func mode(_ m: CGDisplayMode) -> Mode { Mode(id: m.ioDisplayModeID, w: m.width, h: m.height, pw: m.pixelWidth, ph: m.pixelHeight) }

  private static func active() -> [CGDirectDisplayID] {
    var n: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    CGGetActiveDisplayList(16, &ids, &n)
    return Array(ids.prefix(Int(n)))
  }
}

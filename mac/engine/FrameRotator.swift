// Поворот кадра на видеочипе (VTPixelRotationSession) — для монитора Малинки, повешенного вертикально или вверх ногами
// (docs/ROTATION.md). Дисплей Mac — в положении, как его видит человек (вертикальный — 1440×2560), а по HDMI монитор
// ждёт свои 2560×1440: кадр поворачивается обратно перед сжатием. Замер: 1440×2560 → 2560×1440 NV12 — 1,5 мс.
import CoreVideo
import Foundation
import VideoToolbox

final class FrameRotator {
  /// Как повернули монитор по часовой: 90, 180, 270 (0 — поворота нет, создавать не нужно).
  let degrees: Int
  let outWidth: Int, outHeight: Int
  private let session: VTPixelRotationSession
  private var pool: CVPixelBufferPool?
  private var poolFormat: OSType = 0

  init?(degrees: Int, outWidth: Int, outHeight: Int) {
    guard [90, 180, 270].contains(degrees) else { return nil }
    var s: VTPixelRotationSession?
    guard VTPixelRotationSessionCreate(nil, &s) == noErr, let rs = s else { return nil }
    // монитор повернули по часовой на 90° — его верх теперь справа: картинку — против часовой, чтобы верх стола оказался
    // вверху; против часовой (270°) — наоборот
    let r = degrees == 90 ? kVTRotation_CCW90 : degrees == 270 ? kVTRotation_CW90 : kVTRotation_180
    VTSessionSetProperty(rs, key: kVTPixelRotationPropertyKey_Rotation, value: r)
    session = rs
    self.degrees = degrees; self.outWidth = outWidth; self.outHeight = outHeight
  }

  deinit { VTPixelRotationSessionInvalidate(session) }

  /// Повёрнутый кадр (из своего запаса буферов; цветовые пометки — как у исходного). nil — не вышло.
  func rotate(_ src: CVPixelBuffer) -> CVPixelBuffer? {
    let fmt = CVPixelBufferGetPixelFormatType(src)
    if pool == nil || fmt != poolFormat {
      let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: fmt, kCVPixelBufferWidthKey: outWidth,
                                    kCVPixelBufferHeightKey: outHeight, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
      var p: CVPixelBufferPool?
      CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
      pool = p
      poolFormat = fmt
    }
    guard let pool else { return nil }
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
    guard VTPixelRotationSessionRotateImage(session, src, dst) == noErr else { return nil }
    CVBufferPropagateAttachments(src, dst)
    return dst
  }
}

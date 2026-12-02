// rot_probe — сколько стоит повернуть кадр на 90° на видеочипе (VTPixelRotationSession) — для вертикального монитора
// Малинки (docs/RESEARCH.md, «Поворот»): NV12 1440×2560 → 2560×1440, как кадр захвата перед кодером.
//   tools/probe rot_probe -r [n=300] [w=1440] [h=2560]
import CoreVideo
import Foundation
import VideoToolbox

let args = Array(CommandLine.arguments.dropFirst())
func arg(_ n: String) -> String? { args.first { $0.hasPrefix(n + "=") }.map { String($0.dropFirst(n.count + 1)) } }
let n = Int(arg("n") ?? "300") ?? 300, w = Int(arg("w") ?? "1440") ?? 1440, h = Int(arg("h") ?? "2560") ?? 2560

func buffer(_ w: Int, _ h: Int) -> CVPixelBuffer {
  var pb: CVPixelBuffer?
  let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
  CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
  return pb!
}
let src = buffer(w, h), dst = buffer(h, w)
var s: VTPixelRotationSession?
guard VTPixelRotationSessionCreate(nil, &s) == noErr, let rs = s else { print("нет VTPixelRotationSession"); exit(1) }
VTSessionSetProperty(rs, key: kVTPixelRotationPropertyKey_Rotation, value: kVTRotation_CW90)
var times: [Double] = []
for i in 0..<n {
  let t0 = DispatchTime.now().uptimeNanoseconds
  let st = VTPixelRotationSessionRotateImage(rs, src, dst)
  let t1 = DispatchTime.now().uptimeNanoseconds
  if st != noErr { print("ошибка \(st) на \(i)"); exit(1) }
  if i >= 10 { times.append(Double(t1 - t0) / 1e6) }
}
times.sort()
print(String(format: "поворот %d×%d → %d×%d NV12: медиана %.2f мс, 95 %% %.2f, худший %.2f (из %d)", w, h, h, w,
             times[times.count / 2], times[times.count * 95 / 100], times.last!, times.count))

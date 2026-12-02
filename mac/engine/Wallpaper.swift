// Обои экрана Малинки — для её экрана «часы на обоях», когда Mac уходит (docs/STREAM.md, «Обои и часы»).
// Снимок — только обои этого дисплея: окна, значки стола, Dock и строка меню — мимо (всё, что выше слоя обоев).
// Тем же путём, что кадры (Capture): тот же размер и масштаб, NV12 узкий BT.709; сжатие — HEVC тех же настроек одним
// опорным кадром, качественнее потока. Pi распаковывает его тем же стандартом — те же значения пикселей, что у
// картинки, поэтому растворение картинки в обои — без шва: уходят окна, обои стоят.
// Отправка — кусками (PiLink.sendWall); Pi отвечает, каких нет, пока не соберёт и не запишет.
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import VideoToolbox

final class Wallpaper: @unchecked Sendable {
  struct Shot { let pb: CVPixelBuffer; let hash: UInt64 }
  let displayID: CGDirectDisplayID
  let width: Int, height: Int
  private let lock = NSLock()
  private var sentHash: UInt64?     // какие обои у Pi (по нашему счёту)
  private var acks: [UInt32: [Int]] = [:]
  private let ackSignal = DispatchSemaphore(value: 0)
  private var nextId = UInt32.random(in: 1..<UInt32.max / 2)
  private var busy = false

  /// Монитор повёрнут — снимок поворачивается в положение монитора перед сжатием (docs/ROTATION.md).
  var rotator: FrameRotator?

  init(displayID: CGDirectDisplayID, width: Int, height: Int) {
    self.displayID = displayID; self.width = width; self.height = height
  }

  /// Снимок обоев дисплея — как кадр захвата. Слой обоев — ниже «стола» (CGWindowLevelForKey(.desktopWindow)): всё,
  /// что не ниже его, не снимается. ~0,1 с.
  func snapshot() async throws -> Shot {
    // спящий дисплей снимается чёрным (было 24.11: крышку закрыли на батарее — Малинке ушли «обои» в 1 КБ)
    if CGDisplayIsAsleep(displayID) != 0 {
      throw NSError(domain: "popkad", code: 24, userInfo: [NSLocalizedDescriptionKey: "обои: дисплей спит — не снимаю"])
    }
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let map = ScreenMap.of(displayID, width: width, height: height)   // видеоповтор — обои того экрана, с полосами
    guard let d = content.displays.first(where: { $0.displayID == (map?.source ?? displayID) }) else {
      throw NSError(domain: "popkad", code: 20, userInfo: [NSLocalizedDescriptionKey: "обои: дисплея нет"])
    }
    let desktop = Int(CGWindowLevelForKey(.desktopWindow))
    let filter = SCContentFilter(display: d, excludingWindows: content.windows.filter { $0.windowLayer >= desktop })
    let c = SCStreamConfiguration()
    c.width = width
    c.height = height
    c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    c.colorSpaceName = CGColorSpace.sRGB
    c.showsCursor = false
    if let map, map.mirrored { c.destinationRect = map.content }
    let sb = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: c)
    guard let pb = CMSampleBufferGetImageBuffer(sb) else {
      throw NSError(domain: "popkad", code: 21, userInfo: [NSLocalizedDescriptionKey: "обои: снимок пуст"])
    }
    if Wallpaper.black(pb) {
      throw NSError(domain: "popkad", code: 25, userInfo: [NSLocalizedDescriptionKey: "обои: снимок чёрный (дисплей гас) — не шлю"])
    }
    return Shot(pb: pb, hash: Wallpaper.hash(pb))
  }

  /// Отпечаток снимка — сменились ли обои (каждый 16-й байт каждой 4-й строки яркости и цвета).
  /// Весь чёрный: ни одна точка яркости (каждая 16-я каждой 8-й строки) не светлее 24 из 255 — дисплей гас.
  static func black(_ pb: CVPixelBuffer) -> Bool {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return false }
    let rows = CVPixelBufferGetHeightOfPlane(pb, 0), stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let w = CVPixelBufferGetWidthOfPlane(pb, 0)
    for r in Swift.stride(from: 0, to: rows, by: 8) {
      for x in Swift.stride(from: 0, to: w, by: 16) where y[r * stride + x] > 24 { return false }
    }
    return true
  }

  static func hash(_ pb: CVPixelBuffer) -> UInt64 {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for p in 0..<CVPixelBufferGetPlaneCount(pb) {
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)?.assumingMemoryBound(to: UInt8.self) else { continue }
      let rows = CVPixelBufferGetHeightOfPlane(pb, p), stride = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
      let w = CVPixelBufferGetWidthOfPlane(pb, p) * (p == 0 ? 1 : 2)
      for y in Swift.stride(from: 0, to: rows, by: 4) {
        for x in Swift.stride(from: 0, to: w, by: 16) { h = (h ^ UInt64(base[y * stride + x])) &* 0x100_0000_01b3 }
      }
    }
    return h
  }

  /// Один опорный кадр HEVC (Annex B, с VPS/SPS/PPS) — настройки цвета и профиля те же, что у кодера потока.
  static func encode(_ pb: CVPixelBuffer) throws -> Data {
    var made: VTCompressionSession?
    let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    let st = VTCompressionSessionCreate(allocator: nil, width: Int32(CVPixelBufferGetWidth(pb)), height: Int32(CVPixelBufferGetHeight(pb)),
                                        codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec as CFDictionary,
                                        imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                        compressionSessionOut: &made)
    guard st == noErr, let s = made else {
      throw NSError(domain: "popkad", code: 22, userInfo: [NSLocalizedDescriptionKey: "обои: кодер не создан (\(st))"])
    }
    defer { VTCompressionSessionInvalidate(s) }
    let props: [(CFString, CFTypeRef)] = [
      (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse),
      (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
      (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
      (kVTCompressionPropertyKey_Quality, 0.85 as CFNumber),
      (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
      (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
      (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ]
    for (k, v) in props { VTSessionSetProperty(s, key: k, value: v) }
    final class Box: @unchecked Sendable { var data: Data?; var status: OSStatus = noErr }
    let box = Box()
    VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: .zero, duration: .invalid,
                                    frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary,
                                    infoFlagsOut: nil) { status, _, sb in
      box.status = status
      if status == noErr, let sb { box.data = Encoder.annexB(sb).0 }
    }
    VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    guard let d = box.data, !d.isEmpty else {
      throw NSError(domain: "popkad", code: 23, userInfo: [NSLocalizedDescriptionKey: "обои: не сжались (\(box.status))"])
    }
    return d
  }

  /// Ответ Pi (поток приёма PiLink).
  func ack(_ id: UInt32, missing: [Int]) {
    lock.lock(); acks[id] = missing; lock.unlock()
    ackSignal.signal()
  }

  /// Снять обои и, если сменились, отдать Pi; done — итог строкой для журнала (nil — не менялись или отправка уже
  /// идёт), не на главной очереди. Снимок ~0,1 с, сжатие и отправка — своим потоком, не дольше deadline секунд.
  func push(link: PiLink, deadline: Double = 4, done: @escaping (String?) -> Void) {
    let free: Bool = lock.withLock { if busy { return false }; busy = true; return true }
    guard free else { done(nil); return }
    let finish: (String?) -> Void = { [self] r in lock.withLock { busy = false }; done(r) }
    Task {
      let t0 = nowNs()
      let shot: Shot
      do { shot = try await snapshot() } catch { finish(error.localizedDescription); return }
      DispatchQueue.global(qos: .userInitiated).async { [self] in finish(send(shot, link: link, t0: t0, deadline: deadline)) }
    }
  }

  private func send(_ shot: Shot, link: PiLink, t0: UInt64, deadline: Double) -> String? {
    let t1 = nowNs()
    if lock.withLock({ sentHash == shot.hash }) { return nil }
    let data: Data
    let pb = rotator?.rotate(shot.pb) ?? shot.pb
    do { data = try Wallpaper.encode(pb) } catch { return error.localizedDescription }
    let t2 = nowNs()
    let id: UInt32 = lock.withLock { nextId &+= 1; acks.removeAll(); return nextId }
    let end = t0 + UInt64(deadline * 1e9)
    var indices: [Int]? = nil
    var rounds = 0
    // кусок за куском; Pi отвечает, каких нет (пусто — собрал и записал), молчит — послать всё заново
    while nowNs() < end && rounds < 12 {
      rounds += 1
      link.sendWall(id: id, data: data, indices: indices)
      let waitUntil = min(end, nowNs() + 600_000_000)
      var answer: [Int]?
      while answer == nil && nowNs() < waitUntil {
        _ = ackSignal.wait(timeout: .now() + .milliseconds(50))
        answer = lock.withLock { acks.removeValue(forKey: id) }
      }
      guard let a = answer else { indices = nil; continue }
      if a.isEmpty {
        lock.withLock { sentHash = shot.hash }
        return String(format: "обои → приёмник: %d КБ, снимок %.0f мс, сжатие %.0f мс, передача %.0f мс (%d %@)",
                      data.count / 1024, Double(t1 - t0) / 1e6, Double(t2 - t1) / 1e6, Double(nowNs() - t2) / 1e6,
                      rounds, rounds == 1 ? "раз" : "раза")
      }
      indices = a
    }
    return "обои → приёмник: не дошли за \(deadline) с (\(data.count / 1024) КБ, \(rounds) попыток)"
  }
}

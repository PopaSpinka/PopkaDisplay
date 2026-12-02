// Звуковое устройство PopkaDisplay (драйвер mac/audio, docs/AUDIO.md) ↔ программа: UDP внутри Mac. Драйвер шлёт на
// 127.0.0.1:47210 «я здесь» (раз в полсекунды) и звук (float32 стерео 48 кГц, кусками до 480 кадров, с мигом, когда
// служба звука хочет слышать первый кадр — тики mach); программа
// отвечает на адрес драйвера раз в полсекунды: есть ли монитор (нет — устройства в macOS нет), поправка часов
// устройства (ppm — от запаса на Pi) и задержка до звука из монитора (кадров — macOS сообщит её программам).
import Darwin
import Foundation

final class AudioDevice: @unchecked Sendable {
  static let shared = AudioDevice()
  static let port: UInt16 = 47210

  /// Звук от устройства (поток приёма): отсчёты, кадров, когда играть первый кадр (нс часов Mac; 0 — не сказано).
  var onSamples: ((UnsafePointer<Float>, Int, UInt64) -> Void)? {
    get { lock.lock(); defer { lock.unlock() }; return samples }
    set { lock.lock(); samples = newValue; lock.unlock() }
  }
  /// Монитор есть — устройство видно в macOS. Сразу — драйверу.
  var present: Bool {
    get { lock.lock(); defer { lock.unlock() }; return isPresent }
    set { lock.lock(); isPresent = newValue; lock.unlock(); control() }
  }
  var ppm: Double { get { lock.lock(); defer { lock.unlock() }; return rate } set { lock.lock(); rate = newValue; lock.unlock() } }
  var latencyFrames: UInt32 { get { lock.lock(); defer { lock.unlock() }; return latency } set { lock.lock(); latency = newValue; lock.unlock() } }
  /// Драйвер стоит и жив (его «я здесь» было меньше 2 с назад).
  var driverAlive: Bool { lock.lock(); defer { lock.unlock() }; return lastHello > 0 && DispatchTime.now().uptimeNanoseconds - lastHello < 2_000_000_000 }
  var onNote: ((String) -> Void)?

  private let lock = NSLock()
  private var samples: ((UnsafePointer<Float>, Int, UInt64) -> Void)?
  private let timebase: (numer: UInt64, denom: UInt64) = { var t = mach_timebase_info(); mach_timebase_info(&t); return (UInt64(t.numer), UInt64(t.denom)) }()
  private var isPresent = false, rate = 0.0, latency: UInt32 = 0
  private var fd: Int32 = -1
  private var driver = sockaddr_in()
  private var haveDriver = false, lastHello: UInt64 = 0
  private var timer: DispatchSourceTimer?
  private var started = false

  private init() {}

  /// Слушать драйвер (раз за программу). false — порт занят (вторая программа?).
  @discardableResult func start() -> Bool {
    lock.lock(); defer { lock.unlock() }
    if started { return fd >= 0 }
    started = true
    fd = socket(AF_INET, SOCK_DGRAM, 0)
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_addr.s_addr = inet_addr("127.0.0.1")
    a.sin_port = Self.port.bigEndian
    let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if ok != 0 { Darwin.close(fd); fd = -1; return false }
    let t = Thread { [unowned self] in self.receiveLoop() }
    t.qualityOfService = .userInteractive
    t.start()
    let tm = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
    tm.schedule(deadline: .now() + 0.5, repeating: .milliseconds(500))
    tm.setEventHandler { [weak self] in self?.control() }
    tm.resume()
    timer = tm
    return true
  }

  private func control() {
    lock.lock()
    guard fd >= 0, haveDriver else { lock.unlock(); return }
    var c = [UInt8](repeating: 0, count: 24)
    c.withUnsafeMutableBytes { p in
      p.storeBytes(of: UInt32(0x4341_4B50), toByteOffset: 0, as: UInt32.self)   // PKAC
      p.storeBytes(of: UInt8(isPresent ? 1 : 0), toByteOffset: 4, as: UInt8.self)
      p.storeBytes(of: rate, toByteOffset: 8, as: Double.self)
      p.storeBytes(of: latency, toByteOffset: 16, as: UInt32.self)
    }
    var d = driver
    let f = fd
    lock.unlock()
    _ = c.withUnsafeBytes { b in
      withUnsafePointer(to: &d) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        sendto(f, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
  }

  private func receiveLoop() {
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
      var from = sockaddr_in()
      var fl = socklen_t(MemoryLayout<sockaddr_in>.size)
      let n = buf.withUnsafeMutableBytes { b in
        withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, b.count, 0, $0, &fl) } }
      }
      guard n >= 16 else { if n < 0 && errno != EINTR { return }; continue }
      let magic = buf.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
      if magic == 0x4841_4B50 {   // PKAH — драйвер здесь
        lock.lock()
        let first = !haveDriver || from.sin_port != driver.sin_port
        driver = from; haveDriver = true; lastHello = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
        if first { onNote?("звуковое устройство: драйвер на связи"); control() }
      } else if magic == 0x4441_4B50, n >= 24 {   // PKAD — звук: заголовок 24 байта, потом отсчёты
        let frames = Int(buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self) })
        let ticks = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self) }
        guard n >= 24 + frames * 8 else { continue }
        let due = ticks == 0 ? 0 : ticks * timebase.numer / timebase.denom
        lock.lock(); let f = samples; lock.unlock()
        buf.withUnsafeBytes { b in f?(b.baseAddress!.advanced(by: 24).assumingMemoryBound(to: Float.self), frames, due) }
      }
    }
  }
}

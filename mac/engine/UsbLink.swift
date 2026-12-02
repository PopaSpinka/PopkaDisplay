// Провод USB до планшета (этап 7.6, docs/TABLET.md «Провод USB»): режим аксессуара Android (AOA) через IOUSBHost.
// Сторож (UsbLink) раз в полсекунды смотрит на USB: планшет с известным серийным номером (его сообщает сам планшет,
// сообщение Device) — переключить в аксессуар «Popka PopkaDisplay» служебными запросами AOA (устройство целиком
// держит adb — тогда через свободный интерфейс: канал управления у устройства один); аксессуар с этим номером —
// открыть его интерфейс 0 (UsbPipe). Чужие Android-устройства не трогаются.
// Провод — записи «u16 длина | пакет» подряд, те же пакеты, что по Wi-Fi (тот же шифр); длина 0 — заполнитель:
// передача, длина которой кратна 512, иначе ждала бы на планшете следующую (конец передачи USB — короткий пакет).
import Foundation
import IOKit
import IOUSBHost

final class UsbLink: @unchecked Sendable {
  let serial: String
  var onPipe: ((UsbPipe) -> Void)?        // аксессуар открыт — путь готов (из своего потока)
  var onNote: ((String) -> Void)?
  private let q = DispatchQueue(label: "popka.usb", qos: .userInitiated)
  private var timer: DispatchSourceTimer?
  private var pipe: UsbPipe?
  private var switchedAt = 0.0, failNoted = false, retryAt = 0.0, silentNoted = false, switchNoted = false

  static let googleVID = 0x18D1, accessoryPIDs = [0x2D00, 0x2D01]   // аксессуар; 2D01 — аксессуар и adb

  init(serial: String) { self.serial = serial }

  func start() {
    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now(), repeating: .milliseconds(500))
    t.setEventHandler { [weak self] in self?.tick() }
    t.resume()
    timer = t
  }

  func stop() {
    timer?.cancel()
    timer = nil
    q.sync { pipe?.close("провод: сеанс закрыт"); pipe = nil }
  }

  private func tick() {
    if let p = pipe, p.alive { return }
    let now = Date().timeIntervalSince1970
    if let p = pipe, !p.confirmed {   // открыли, а планшет по проводу не ответил: приложение не читает (нет разрешения?)
      retryAt = now + 10
      if !silentNoted { silentNoted = true; onNote?("провод: планшет по нему не отвечает — снова через 10 с (разрешение на аксессуар?)") }
    }
    if let p = pipe, p.confirmed { silentNoted = false }
    pipe = nil
    guard now >= retryAt else { return }
    guard let dev = Self.find(serial: serial) else { return }
    defer { IOObjectRelease(dev) }
    let vid = Self.prop(dev, "idVendor") as? Int ?? 0, pid = Self.prop(dev, "idProduct") as? Int ?? 0
    if vid == Self.googleVID, Self.accessoryPIDs.contains(pid) {
      do {
        let p = try UsbPipe(device: dev)
        pipe = p
        failNoted = false
        if !silentNoted { onNote?("провод: аксессуар открыт (\(Self.speed(dev))) — пробую") }
        onPipe?(p)
      } catch {
        if !failNoted { failNoted = true; onNote?("провод: аксессуар не открыть — \(error.localizedDescription)") }
      }
      return
    }
    let t = Date().timeIntervalSince1970
    guard t - switchedAt > 10 else { return }   // переключили, а аксессуар не появился — не дёргать чаще раза в 10 с
    do {
      try Self.switchToAccessory(dev)
      switchedAt = t
      switchNoted = false
      onNote?("провод: планшет \(serial) — в режим аксессуара")
    } catch {   // только что воткнули — интерфейсы ещё заняты (adb, система): снова через полсекунды, в журнал — раз
      if !switchNoted { switchNoted = true; onNote?("провод: в аксессуар пока не переключить — \(error.localizedDescription)") }
    }
  }

  // MARK: USB

  static func prop(_ s: io_service_t, _ k: String) -> Any? {
    IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
  }

  static func speed(_ s: io_service_t) -> String {
    switch prop(s, "Device Speed") as? Int ?? -1 {
    case 2: return "USB 2, 480 Мбит/с"
    case 3: return "USB 3, 5 Гбит/с"
    case 4: return "USB 3, 10 Гбит/с"
    case let x: return "скорость \(x)"
    }
  }

  /// Устройство USB с этим серийным номером (обычный режим или уже аксессуар — номер тот же).
  static func find(serial: String) -> io_service_t? {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(it) }
    while case let s = IOIteratorNext(it), s != 0 {
      if prop(s, "kUSBSerialNumberString") as? String == serial { return s }
      IOObjectRelease(s)
    }
    return nil
  }

  /// Служебные запросы AOA: версия (51), строки (52), старт (53) — планшет переподключится аксессуаром (~3,5 с).
  static func switchToAccessory(_ dev: io_service_t) throws {
    let o = try control(dev)
    defer { o.destroy() }
    func req(_ type: UInt8, _ r: UInt8, _ index: UInt16 = 0, _ data: NSMutableData? = nil) throws {
      var q = IOUSBDeviceRequest()
      q.bmRequestType = type; q.bRequest = r; q.wValue = 0; q.wIndex = index; q.wLength = UInt16(data?.length ?? 0)
      var n = 0
      try o.__send(q, data: data, bytesTransferred: &n, completionTimeout: 2)
    }
    let v = NSMutableData(length: 2)!
    try req(0xC0, 51, 0, v)
    guard v.bytes.load(as: UInt16.self) >= 1 else { throw NSError(domain: "usb", code: 1, userInfo: [NSLocalizedDescriptionKey: "AOA нет"]) }
    for (i, s) in ["Popka", "PopkaDisplay", "Второй экран Mac", "1", "", "popka"].enumerated() {
      try req(0x40, 52, UInt16(i), NSMutableData(data: Data(s.utf8) + Data([0])))
    }
    try req(0x40, 53)
  }

  /// Канал управления: устройство, а если его целиком держит другой (adb) — свободный интерфейс.
  private static func control(_ dev: io_service_t) throws -> IOUSBHostObject {
    if let d = try? IOUSBHostDevice(__ioService: dev, options: [], queue: nil, interestHandler: nil) { return d }
    var it: io_iterator_t = 0
    IORegistryEntryGetChildIterator(dev, kIOServicePlane, &it)
    defer { IOObjectRelease(it) }
    while case let c = IOIteratorNext(it), c != 0 {
      defer { IOObjectRelease(c) }
      if IOObjectConformsTo(c, "IOUSBHostInterface") != 0, prop(c, "UsbExclusiveOwner") == nil,
         let i = try? IOUSBHostInterface(__ioService: c, options: [], queue: nil, interestHandler: nil) { return i }
    }
    throw NSError(domain: "usb", code: 2, userInfo: [NSLocalizedDescriptionKey: "устройство занято, свободного интерфейса нет"])
  }
}

/// Открытый аксессуар: интерфейс 0, два конца bulk; чтение и запись — свои потоки.
final class UsbPipe: @unchecked Sendable {
  var onPacket: ((UnsafeRawBufferPointer, UInt64) -> Void)?   // пакет и когда прочитан (часы Mac, нс)
  var onClose: ((String) -> Void)?
  var confirmed = false                    // планшет ответил по проводу — сеанс шёл по нему
  private let iface: IOUSBHostInterface
  private let pin: IOUSBHostPipe, pout: IOUSBHostPipe
  private let cond = NSCondition()
  private var pending = Data()
  private var dead = false
  private(set) var rxBytes = 0, txBytes = 0, dropped = 0

  var alive: Bool { cond.lock(); defer { cond.unlock() }; return !dead }

  init(device: io_service_t) throws {
    var it: io_iterator_t = 0
    IORegistryEntryGetChildIterator(device, kIOServicePlane, &it)
    defer { IOObjectRelease(it) }
    var found: IOUSBHostInterface?
    while case let c = IOIteratorNext(it), c != 0 {
      defer { IOObjectRelease(c) }
      if IOObjectConformsTo(c, "IOUSBHostInterface") != 0, UsbLink.prop(c, "bInterfaceNumber") as? Int == 0 {
        found = try IOUSBHostInterface(__ioService: c, options: [], queue: nil, interestHandler: nil)
      }
    }
    guard let i = found else { throw NSError(domain: "usb", code: 3, userInfo: [NSLocalizedDescriptionKey: "нет интерфейса аксессуара"]) }
    iface = i
    func first(_ addrs: [Int]) -> IOUSBHostPipe? { addrs.lazy.compactMap { try? i.copyPipe(withAddress: $0) }.first }
    guard let a = first(Array(0x81...0x8F)), let b = first(Array(0x01...0x0F)) else {
      i.destroy()
      throw NSError(domain: "usb", code: 4, userInfo: [NSLocalizedDescriptionKey: "нет концов bulk"])
    }
    pin = a; pout = b
    let r = Thread { [unowned self] in self.readLoop() }
    r.qualityOfService = .userInteractive
    r.start()
    let w = Thread { [unowned self] in self.writeLoop() }
    w.qualityOfService = .userInteractive
    w.start()
  }

  /// Пакет — планшету (запись копит, пока идёт прошлая передача: всё накопленное уходит одной).
  func write(_ p: UnsafeRawBufferPointer) {
    cond.lock()
    defer { cond.unlock() }
    guard !dead else { return }
    if pending.count > 8 << 20 { dropped += 1; return }   // планшет не читает
    var n = UInt16(p.count).littleEndian
    withUnsafeBytes(of: &n) { pending.append(contentsOf: $0) }
    pending.append(contentsOf: p)
    cond.signal()
  }

  func close(_ why: String) {
    cond.lock()
    if dead { cond.unlock(); return }
    dead = true
    cond.broadcast()
    cond.unlock()
    try? pin.__abort(with: .synchronous)
    try? pout.__abort(with: .synchronous)
    iface.destroy()
    onClose?(why)
  }

  private func readLoop() {
    let buf = NSMutableData(length: 65536)!
    var acc = [UInt8](), have = 0
    acc.reserveCapacity(1 << 18)
    while alive {
      var n = 0
      do { try pin.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: 0) }
      catch { close("провод: чтение — \(error.localizedDescription)"); return }
      let t = DispatchTime.now().uptimeNanoseconds
      cond.lock(); rxBytes += n; cond.unlock()
      acc.append(contentsOf: UnsafeRawBufferPointer(start: buf.bytes, count: n))
      have = acc.count
      var p = 0
      acc.withUnsafeBytes { a in
        while have - p >= 2 {
          let len = Int(a[p]) | Int(a[p + 1]) << 8
          if have - p < 2 + len { break }
          if len > 0 { onPacket?(UnsafeRawBufferPointer(rebasing: a[(p + 2)..<(p + 2 + len)]), t) }
          p += 2 + len
        }
      }
      if p > 0 { acc.removeFirst(p) }
    }
  }

  private func writeLoop() {
    while true {
      cond.lock()
      while pending.isEmpty && !dead { cond.wait() }
      if dead { cond.unlock(); return }
      var chunk = pending
      pending.removeAll(keepingCapacity: true)
      cond.unlock()
      if chunk.count % 512 == 0 { chunk.append(contentsOf: [0, 0]) }   // заполнитель: конец передачи — короткий пакет
      let d = NSMutableData(data: chunk)
      var n = 0
      do { try pout.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 2) }
      catch { close("провод: запись — \(error.localizedDescription)"); return }
      cond.lock(); txBytes += n; cond.unlock()
    }
  }
}
